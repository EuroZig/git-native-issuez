//! The REST sources: GitHub's API v3 and Gitea's `/api/v1`, which Forgejo
//! serves too. They build the requests and decode the answers; a transport
//! (contract.zig) moves the bytes: `gh api` or `gt api` today, HTTP later.

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("contract.zig");
const IsoDate = @import("../format/time.zig").IsoDate;

const Value = std.json.Value;

pub const Dialect = enum { github, gitea };

/// The issue or comment a target (`repos/<owner>/<name>/...`) is about:
/// `issues/12`, `issues/comments/7`; null for the rest. Read after the
/// repository: an owner or a repository named `issues` is neither.
fn resourceOf(target: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, target, "repos/")) return null;
    const owner_end = std.mem.findScalarPos(u8, target, "repos/".len, '/') orelse return null;
    const name_end = std.mem.findScalarPos(u8, target, owner_end + 1, '/') orelse return null;
    const at = name_end + 1;
    if (!std.mem.startsWith(u8, target[at..], "issues/")) return null;
    var end = at + "issues/".len;
    if (std.mem.startsWith(u8, target[end..], "comments/")) end += "comments/".len;
    const digits = end;
    while (end < target.len and std.ascii.isDigit(target[end])) end += 1;
    if (end == digits) return null;
    return target[at..end];
}

test resourceOf {
    try std.testing.expectEqualStrings("issues/41", resourceOf("repos/o/r/issues/41/reactions").?);
    const comment = resourceOf("repos/o/r/issues/comments/7/reactions").?;
    try std.testing.expectEqualStrings("issues/comments/7", comment);
    try std.testing.expectEqualStrings("issues/41", resourceOf("repos/issues/issues/issues/41").?);
    try std.testing.expectEqualStrings("issues/3", resourceOf("repos/o/issues/issues/3").?);
    try std.testing.expect(resourceOf("repos/o/issues/labels") == null);
    try std.testing.expect(resourceOf("repos/o/r/issues?state=all") == null);
    try std.testing.expect(resourceOf("user") == null);
}

/// Where a URL's `page=` number is (the parameter, not `per_page=`).
fn pageNumberAt(url: []const u8) ?struct { start: usize, end: usize } {
    const query = std.mem.findScalar(u8, url, '?') orelse return null;
    var i = query;
    while (std.mem.findPos(u8, url, i, "page=")) |k| : (i = k + 1) {
        if (url[k - 1] != '?' and url[k - 1] != '&') continue;
        var end = k + "page=".len;
        const start = end;
        while (end < url.len and std.ascii.isDigit(url[end])) end += 1;
        if (end == start) return null;
        return .{ .start = start, .end = end };
    }
    return null;
}

test pageNumberAt {
    const u = "https://h/api/v1/repos/o/r/issues?limit=50&page=2&state=all";
    const at = pageNumberAt(u).?;
    try std.testing.expectEqualStrings("2", u[at.start..at.end]);
    try std.testing.expect(pageNumberAt("https://h/x?per_page=100") == null);
    const v = "https://h/x?page=12";
    try std.testing.expectEqualStrings("12", v[pageNumberAt(v).?.start..pageNumberAt(v).?.end]);
}

/// A GitHub, Gitea or Forgejo repository read over transport `T`: the
/// dialect follows the repository's forge.
pub fn Rest(comptime T: type) type {
    contract.assertTransport(T);
    return struct {
        const Self = @This();
        pub const Error = contract.SourceError;

        transport: *T,
        repo: contract.Repository,
        dialect: Dialect,
        problem_buf: [512]u8 = undefined,
        problem_len: usize = 0,
        /// The transport's problem is the one to report.
        problem_from_transport: bool = false,
        /// The last answer's HTTP status.
        status: u16 = 0,
        /// Name → the forge's ID, for labels and milestones: read once,
        /// in the arena of the first write that needs them. Pass the same
        /// arena for a run.
        labels: ?std.StringHashMapUnmanaged(u64) = null,
        milestone_ids: ?std.StringHashMapUnmanaged(u64) = null,
        budget: ?*contract.WriteBudget = null,
        /// `prefetch`'s answers by target, each taken once by the read it
        /// was for; a write drops those it changes. In the prefetch's arena,
        /// until `forgetPrefetched`.
        prefetched: std.StringHashMapUnmanaged(contract.Response) = .empty,
        /// The account and the repository as the forge said, read once a
        /// run (several phases ask), in the arena of the first read.
        account: ?contract.User = null,
        repo_json: ?Value = null,

        pub fn setWriteBudget(self: *Self, budget: ?*contract.WriteBudget) void {
            self.budget = budget;
        }

        fn write(self: *Self) Error!void {
            if (self.budget) |b| b.take() catch
                return self.fail(error.WriteBudget, "write limit reached for {f}", .{self.repo});
        }

        pub fn init(transport: *T, repo: contract.Repository) Self {
            const dialect: Dialect = if (repo.forge == .github) .github else .gitea;
            return .{ .transport = transport, .repo = repo, .dialect = dialect };
        }

        pub fn repository(self: *const Self) contract.Repository {
            return self.repo;
        }

        pub fn problem(self: *const Self) []const u8 {
            if (self.problem_from_transport) return self.transport.problem();
            return self.problem_buf[0..self.problem_len];
        }

        /// Makes `reads` at once where the transport can (HTTP), for the
        /// methods to take their first pages from; the rest, and what
        /// failed here, they read themselves. In `arena`, which outlives
        /// the reads; `forgetPrefetched` before it goes.
        pub fn prefetch(self: *Self, arena: Allocator, reads: []const contract.Read) !void {
            if (!@hasDecl(T, "getMany") or reads.len == 0) return;
            var list: std.ArrayList([]const u8) = .empty;
            // A read asked for twice (a comment with several reactions): once.
            var asked: std.StringHashMapUnmanaged(void) = .empty;
            for (reads) |r| {
                // Read already, and kept: not again.
                if (r == .repo and self.repo_json != null) continue;
                if (r == .user and self.account != null) continue;
                const t = try self.readTarget(arena, r);
                if (self.prefetched.contains(t)) continue;
                if ((try asked.getOrPut(arena, t)).found_existing) continue;
                try list.append(arena, t);
            }
            try self.prefetchTargets(arena, list.items);
        }

        fn prefetchTargets(self: *Self, arena: Allocator, targets: []const []const u8) !void {
            if (!@hasDecl(T, "getMany") or targets.len == 0) return;
            const out = try arena.alloc(?contract.Response, targets.len);
            self.transport.getMany(arena, targets, out);
            for (targets, out) |t, r| {
                const got = r orelse continue;
                // What may pass (a limit, a forge down) is read again, and
                // reported then; a 404 is the same answer twice.
                const kept = (got.status >= 200 and got.status <= 299) or
                    got.status == 404 or got.status == 410;
                if (!kept) continue;
                try self.prefetched.put(arena, t, got);
            }
        }

        pub fn forgetPrefetched(self: *Self) void {
            self.prefetched = .empty;
        }

        /// The first page a read's method asks for.
        fn readTarget(self: *Self, arena: Allocator, r: contract.Read) Allocator.Error![]const u8 {
            return switch (r) {
                .comments => |n| self.dialectPath(
                    arena,
                    "/issues/{d}/comments?per_page=100",
                    "/issues/{d}/comments",
                    .{n},
                ),
                .timeline => |n| self.dialectPath(
                    arena,
                    "/issues/{d}/timeline?per_page=100",
                    "/issues/{d}/timeline?limit=50",
                    .{n},
                ),
                .reactions => |x| self.reactionsTarget(arena, x.number, x.comment),
                .blocked_by => |n| self.dialectPath(
                    arena,
                    "/issues/{d}/dependencies/blocked_by?per_page=100",
                    "/issues/{d}/dependencies?limit=50",
                    .{n},
                ),
                .children => |n| self.path(arena, "/issues/{d}/sub_issues?per_page=100", .{n}),
                .repo => self.repoPath(arena, ""),
                .user => "user",
                .milestones => self.dialectPath(
                    arena,
                    "/milestones?state=all&per_page=100",
                    "/milestones?state=all&limit=50",
                    .{},
                ),
                .issues => |since| self.issuesTarget(arena, .{ .state = .all, .since = since }),
                .refs => |ns| self.refsTarget(arena, ns),
            };
        }

        /// A write's issue (or comment) is read afresh after it.
        fn dropPrefetched(self: *Self, target: []const u8) void {
            self.dropWhere(resourceOf(target) orelse return, "");
        }

        /// Issue `number` is read afresh: a write whose own target doesn't
        /// name it changes it too (a comment's, its list; a link's, the
        /// other side).
        fn dropIssue(self: *Self, number: u64) void {
            var buf: [32]u8 = undefined;
            const of = std.fmt.bufPrint(&buf, "issues/{d}", .{number}) catch unreachable;
            self.dropWhere(of, "");
        }

        /// The prefetched reads of `resource` (null: any issue's) whose path
        /// goes on with `under` ("": all of them).
        fn dropWhere(self: *Self, resource: ?[]const u8, under: []const u8) void {
            if (self.prefetched.count() == 0) return;
            var it = self.prefetched.keyIterator();
            while (it.next()) |k| {
                const other = resourceOf(k.*) orelse continue;
                if (resource) |of| if (!std.mem.eql(u8, other, of)) continue;
                const rest = k.*[@intFromPtr(other.ptr) - @intFromPtr(k.*.ptr) + other.len ..];
                if (!std.mem.startsWith(u8, rest, under)) continue;
                _ = self.prefetched.remove(k.*);
                it = self.prefetched.keyIterator(); // removed under it: again
            }
        }

        fn fail(self: *Self, err: Error, comptime fmt: []const u8, args: anytype) Error {
            self.problem_from_transport = false;
            const text = std.fmt.bufPrint(&self.problem_buf, fmt, args) catch blk: {
                const tail = "...";
                @memcpy(self.problem_buf[self.problem_buf.len - tail.len ..], tail);
                break :blk self.problem_buf[0..];
            };
            self.problem_len = text.len;
            return err;
        }

        fn get(self: *Self, arena: Allocator, target: []const u8) Error!contract.Response {
            self.status = 0;
            if (self.prefetched.fetchRemove(target)) |kv|
                return self.answer(arena, target, kv.value);
            // A transport's errors are SourceError's (assertTransport).
            const r = self.transport.get(arena, target) catch |err| {
                self.problem_from_transport = true;
                return err;
            };
            return self.answer(arena, target, r);
        }

        fn send(
            self: *Self,
            arena: Allocator,
            method: contract.Method,
            target: []const u8,
            body: ?std.json.Value,
        ) Error!contract.Response {
            if (!@hasDecl(T, "send")) @compileError(@typeName(T) ++ " can't write");
            const json: ?[]const u8 = if (body) |v|
                try std.json.Stringify.valueAlloc(arena, v, .{})
            else
                null;
            try self.write();
            return self.sendRequest(arena, method, target, json);
        }

        fn sendRequest(
            self: *Self,
            arena: Allocator,
            method: contract.Method,
            target: []const u8,
            json: ?[]const u8,
        ) Error!contract.Response {
            self.status = 0;
            self.dropPrefetched(target);
            const r = self.transport.send(arena, method, target, json) catch |err| {
                self.problem_from_transport = true;
                return err;
            };
            return self.answer(arena, target, r);
        }

        fn answer(
            self: *Self,
            arena: Allocator,
            target: []const u8,
            r: contract.Response,
        ) Error!contract.Response {
            self.status = r.status;
            if (r.status >= 200 and r.status < 300) return r;
            const message = errorMessage(arena, r.body);
            return switch (r.status) {
                401 => self.fail(error.NotSignedIn, "{s} refused the login ({s}); set {s} " ++
                    "or run `git issue auth login --host {s}`", .{
                    self.repo.host, message, signInVar(self.repo), self.repo.host,
                }),
                403, 429 => if (r.status == 429 or r.rate_limit_remaining == 0 or
                    std.ascii.findIgnoreCase(message, "rate limit") != null)
                    self.fail(error.RateLimited, "{s}'s rate limit: {s}{s}", .{
                        self.repo.host, message, resetText(arena, r),
                    })
                else
                    self.fail(error.Forbidden, "{s} refused {s}: {s}", .{
                        self.repo.host, target, message,
                    }),
                404, 410 => self.fail(error.NotFound, "{s}: not found on {s} ({s})", .{
                    target, self.repo.host, message,
                }),
                // 412: Forgejo's no to closing an issue with open dependencies.
                412, 422 => self.fail(error.Rejected, "{s} refused {s}: {s}", .{
                    self.repo.host, target, validationText(arena, r.body, message),
                }),
                else => self.fail(error.BadResponse, "{s} answered {d} to {s}: {s}", .{
                    self.repo.host, r.status, target, message,
                }),
            };
        }

        /// `target`'s answer, parsed.
        fn getJson(self: *Self, arena: Allocator, target: []const u8) Error!Value {
            const r = try self.get(arena, target);
            return self.parse(arena, target, r.body);
        }

        /// The repository's own.
        fn repoJson(self: *Self, arena: Allocator) Error!Value {
            if (self.repo_json) |v| return v;
            const v = try self.getJson(arena, try self.repoPath(arena, ""));
            self.repo_json = v;
            return v;
        }

        fn parse(
            self: *Self,
            arena: Allocator,
            target: []const u8,
            body: []const u8,
        ) Error!Value {
            return std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch |err| switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                else => self.fail(error.BadResponse, "{s}: not JSON: {s}", .{
                    target, snippet(body),
                }),
            };
        }

        /// Private or internal: not for everyone to read.
        pub fn isPrivate(self: *Self, arena: Allocator) Error!bool {
            const v = try self.repoJson(arena);
            if (field(v, "private")) |p| if (p == .bool and p.bool) return true;
            if (field(v, "internal")) |p| if (p == .bool and p.bool) return true;
            const vis = str(field(v, "visibility")) orelse return false;
            return !std.mem.eql(u8, vis, "public");
        }

        /// Whether the signed-in account may push to the repository (its
        /// `permissions.push`); null when the forge doesn't say (no token).
        pub fn canPush(self: *Self, arena: Allocator) Error!?bool {
            const v = try self.repoJson(arena);
            const perms = field(v, "permissions") orelse return null;
            const push = field(perms, "push") orelse return null;
            return if (push == .bool) push.bool else null;
        }

        /// Where a migrated repository came from (Gitea's `original_url`).
        pub fn originalUrl(self: *Self, arena: Allocator) Error!?[]const u8 {
            if (self.dialect == .github) return null;
            const v = try self.repoJson(arena);
            const url = str(field(v, "original_url")) orelse return null;
            return if (url.len == 0) null else url;
        }

        fn refsTarget(self: *Self, arena: Allocator, ns: []const u8) Allocator.Error![]const u8 {
            return self.dialectPath(
                arena,
                "/git/matching-refs/{s}?per_page=100",
                "/git/refs/{s}",
                .{ns},
            );
        }

        /// The repository's git refs under `refs/<ns>/`, as the forge's
        /// API has them: a sync whose remote is this repository asks
        /// here whether anything moved, over the connection it has open,
        /// instead of a fetch of its own (`git-upload-pack` takes most of
        /// a second on some instances).
        pub fn refs(self: *Self, arena: Allocator, ns: []const u8) Error![]const contract.GitRef {
            const first = try self.refsTarget(arena, ns);
            const list = self.all(arena, first) catch |err| switch (err) {
                // None there: Gitea's answer to a prefix nothing has.
                error.NotFound => return &.{},
                else => |e| return e,
            };
            const prefix = try std.fmt.allocPrint(arena, "refs/{s}/", .{ns});
            var out: std.ArrayList(contract.GitRef) = .empty;
            for (list) |v| {
                const name = str(field(v, "ref")) orelse
                    return self.fail(error.BadResponse, "{s}: a ref without a name", .{first});
                if (!std.mem.startsWith(u8, name, prefix)) continue;
                const sha = str(field(field(v, "object"), "sha")) orelse
                    return self.fail(error.BadResponse, "{s}: {s} without a sha", .{ first, name });
                try out.append(arena, .{ .name = name, .sha = sha });
            }
            return out.items;
        }

        /// Whether `prefetch` makes its reads at once (HTTP): only then is
        /// asking here quicker than a fetch.
        pub fn readsAtOnce(self: *const Self) bool {
            if (!@hasDecl(T, "concurrent")) return false;
            return self.transport.concurrent();
        }

        pub fn check(self: *Self, arena: Allocator) Error!void {
            const target = try self.repoPath(arena, "");
            const v = try self.repoJson(arena);
            if (v != .object)
                return self.fail(error.BadResponse, "{s}: not a repository", .{target});
            if (self.dialect == .github) if (field(v, "has_issues")) |h| if (h == .bool and !h.bool)
                return self.fail(error.NotFound, "{f} has issues turned off", .{self.repo});
        }

        const max_prefetched_pages = 200;

        fn issuesTarget(
            self: *Self,
            arena: Allocator,
            q: contract.Query,
        ) Allocator.Error![]const u8 {
            const since: []const u8 = if (q.since) |t|
                try std.fmt.allocPrint(arena, "&since={s}", .{try isoTime(arena, t)})
            else
                "";
            return q.cursor orelse try self.dialectPath(
                arena,
                "/issues?state={t}&per_page=100&sort=created&direction=asc{s}",
                "/issues?state={t}&type=issues&limit=50{s}",
                .{ q.state, since },
            );
        }

        pub fn issues(self: *Self, arena: Allocator, q: contract.Query) Error!contract.IssuePage {
            const target = try self.issuesTarget(arena, q);
            const r = try self.get(arena, target);
            const v = try self.parse(arena, target, r.body);
            if (self.dialect == .gitea and v == .null) return .{ .issues = &.{}, .next = null };
            if (v != .array) return self.fail(error.BadResponse, "{s}: not a list: {s}", .{
                target, snippet(r.body),
            });
            const list = try arena.alloc(contract.Issue, v.array.items.len);
            for (v.array.items, list) |item, *out|
                out.* = try self.decodeIssue(arena, target, item);
            if (q.cursor == null) if (r.next) |next| if (r.total) |total| {
                try self.prefetchPages(arena, next, total, list.len);
            };
            return .{ .issues = list, .next = r.next };
        }

        /// A listing's other pages at once, where the forge says how many
        /// issues it has (Forgejo's and Gitea's `X-Total-Count`): each
        /// page's `next` as the second page's, `page=2` counted on.
        fn prefetchPages(
            self: *Self,
            arena: Allocator,
            next: []const u8,
            total: u64,
            per_page: usize,
        ) !void {
            if (!@hasDecl(T, "getMany") or per_page == 0) return;
            const pages = std.math.divCeil(u64, total, per_page) catch return;
            // The second alone goes as before; a count past this, a forge's
            // mistake, isn't believed.
            if (pages <= 2 or pages > max_prefetched_pages) return;
            const at = pageNumberAt(next) orelse return;
            if (!std.mem.eql(u8, next[at.start..at.end], "2")) return;
            var targets: std.ArrayList([]const u8) = .empty;
            for (2..pages + 1) |k| try targets.append(arena, try std.fmt.allocPrint(
                arena,
                "{s}{d}{s}",
                .{ next[0..at.start], k, next[at.end..] },
            ));
            try self.prefetchTargets(arena, targets.items);
        }

        pub fn issue(self: *Self, arena: Allocator, number: u64) Error!contract.Issue {
            const target = try self.path(arena, "/issues/{d}", .{number});
            return self.decodeIssue(arena, target, try self.getJson(arena, target));
        }

        pub fn comments(
            self: *Self,
            arena: Allocator,
            number: u64,
        ) Error![]const contract.Comment {
            var target = try self.dialectPath(
                arena,
                "/issues/{d}/comments?per_page=100",
                "/issues/{d}/comments",
                .{number},
            );
            var list: std.ArrayList(contract.Comment) = .empty;
            var pages: u32 = 0;
            while (true) : (pages += 1) {
                if (pages == max_comment_pages) return self.fail(
                    error.BadResponse,
                    "{f}#{d}: more than {d} pages of comments",
                    .{ self.repo, number, max_comment_pages },
                );
                const r = try self.get(arena, target);
                const v = try self.parse(arena, target, r.body);
                if (self.dialect == .gitea and v == .null) break; // Forgejo's empty list
                if (v != .array) return self.fail(error.BadResponse, "{s}: not a list", .{target});
                for (v.array.items) |item| {
                    const id = int(field(item, "id")) orelse
                        return self.fail(error.BadResponse, "{s}: a comment without id", .{target});
                    try list.append(arena, .{
                        .id = id,
                        .author = try self.decodeUser(target, field(item, "user")),
                        .body = str(field(item, "body")) orelse "",
                        .created = try self.time(target, field(item, "created_at")),
                        .updated = self.time(target, field(item, "updated_at")) catch null,
                        .reactions = reactionCount(item),
                    });
                }
                target = r.next orelse break;
            }
            return list.items;
        }

        pub fn user(self: *Self, arena: Allocator, login: []const u8) Error!?contract.User {
            const target = try std.fmt.allocPrint(arena, "users/{f}", .{pathPart(login)});
            const r = self.get(arena, target) catch |err| switch (err) {
                // A repository token without the user scope may not look:
                // the name is only a nicety.
                error.NotFound, error.Forbidden => return null,
                else => |e| return e,
            };
            const v = try self.parse(arena, target, r.body);
            return try self.decodeUser(target, v);
        }

        const max_comment_pages = 1000;

        // --- Writes (the forge contract).

        fn repoPath(
            self: *const Self,
            arena: Allocator,
            rest: []const u8,
        ) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(arena, "repos/{s}/{s}{s}", .{
                self.repo.owner, self.repo.name, rest,
            });
        }

        /// `repos/<owner>/<name>` and `format` with `args`.
        fn path(
            self: *const Self,
            arena: Allocator,
            comptime format: []const u8,
            args: anytype,
        ) Allocator.Error![]const u8 {
            return self.repoPath(arena, try std.fmt.allocPrint(arena, format, args));
        }

        /// `path` in this forge's dialect.
        fn dialectPath(
            self: *const Self,
            arena: Allocator,
            comptime github: []const u8,
            comptime gitea: []const u8,
            args: anytype,
        ) Allocator.Error![]const u8 {
            return switch (self.dialect) {
                .github => self.path(arena, github, args),
                .gitea => self.path(arena, gitea, args),
            };
        }

        pub fn me(self: *Self, arena: Allocator) Error!contract.User {
            // A 403 does not identify the account. A repository-scoped
            // token's author can be learned from the response to a write.
            if (self.account) |a| return a;
            const a = try self.decodeUser("user", try self.getJson(arena, "user"));
            self.account = a;
            return a;
        }

        /// Every page of a list, as one.
        fn all(self: *Self, arena: Allocator, first: []const u8) Error![]const Value {
            var out: std.ArrayList(Value) = .empty;
            var target = first;
            var pages: u32 = 0;
            while (pages < max_comment_pages) : (pages += 1) {
                const r = try self.get(arena, target);
                const v = try self.parse(arena, target, r.body);
                // Forgejo answers `null` for an empty list (an issue's
                // reactions, say).
                if (self.dialect == .gitea and v == .null) break;
                if (v != .array) return self.fail(error.BadResponse, "{s}: not a list", .{target});
                try out.appendSlice(arena, v.array.items);
                target = r.next orelse return out.items;
            }
            if (pages == max_comment_pages) {
                return self.fail(error.BadResponse, "{s}: too many pages", .{first});
            }
            return out.items;
        }

        fn labelIds(self: *Self, arena: Allocator, names: []const []const u8) Error![]const u64 {
            if (self.labels == null) {
                var map: std.StringHashMapUnmanaged(u64) = .empty;
                const first =
                    try self.dialectPath(arena, "/labels?per_page=100", "/labels?limit=50", .{});
                for (try self.all(arena, first)) |l| {
                    const name = str(field(l, "name")) orelse continue;
                    try map.put(arena, name, int(field(l, "id")) orelse 0);
                }
                self.labels = map;
            }
            const ids = try arena.alloc(u64, names.len);
            for (names, ids) |name, *id| {
                if (self.labelId(name)) |known| {
                    id.* = known;
                    continue;
                }
                var obj: std.json.ObjectMap = .empty;
                try obj.put(arena, "name", .{ .string = name });
                try obj.put(arena, "color", .{ .string = switch (self.dialect) {
                    .github => "ededed",
                    .gitea => "#ededed",
                } });
                const target = try self.repoPath(arena, "/labels");
                const r = try self.send(arena, .POST, target, .{ .object = obj });
                const label = try self.parse(arena, target, r.body);
                id.* = int(field(label, "id")) orelse 0;
                try self.labels.?.put(arena, try arena.dupe(u8, name), id.*);
            }
            return ids;
        }

        /// GitHub's label names ignore case (`bug` is `Bug`): it has one,
        /// and refuses to make another (422 `already_exists`).
        fn labelId(self: *const Self, name: []const u8) ?u64 {
            if (self.labels.?.get(name)) |id| return id;
            if (self.dialect != .github) return null;
            var it = self.labels.?.iterator();
            while (it.next()) |e| if (std.ascii.eqlIgnoreCase(e.key_ptr.*, name)) {
                return e.value_ptr.*;
            };
            return null;
        }

        /// GitHub's GraphQL `editor` of the body and the comments; Gitea
        /// doesn't say (null).
        pub fn editors(self: *Self, arena: Allocator, number: u64) Error!?[]const contract.Editor {
            if (self.dialect == .gitea) return null;
            var vars: std.json.ObjectMap = .empty;
            try vars.put(arena, "o", .{ .string = self.repo.owner });
            try vars.put(arena, "r", .{ .string = self.repo.name });
            try vars.put(arena, "n", .{ .integer = @intCast(number) });
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "query", .{ .string = editors_query });
            try obj.put(arena, "variables", .{ .object = vars });
            const payload = try std.json.Stringify.valueAlloc(arena, Value{ .object = obj }, .{});
            const r = try self.sendRequest(arena, .POST, "graphql", payload);
            const v = try self.parse(arena, "graphql", r.body);
            const node = field(field(field(v, "data"), "repository"), "issue") orelse
                return self.fail(error.BadResponse, "graphql: no issue #{d}", .{number});
            var out: std.ArrayList(contract.Editor) = .empty;
            if (str(field(field(node, "editor"), "login"))) |l|
                try out.append(arena, .{ .user = .{ .login = l } });
            if (field(field(node, "comments"), "nodes")) |ns| if (ns == .array) {
                for (ns.array.items) |c| {
                    const id = int(field(c, "databaseId")) orelse continue;
                    const l = str(field(field(c, "editor"), "login")) orelse continue;
                    try out.append(arena, .{ .comment = id, .user = .{ .login = l } });
                }
            };
            return out.items;
        }

        /// The repository's hidden comments: GitHub's minimized ones, read
        /// with GraphQL a hundred issues a page (of each its last hundred
        /// comments); Gitea and Forgejo hide none.
        pub fn hidden(self: *Self, arena: Allocator) Error![]const contract.Hidden {
            if (self.dialect == .gitea) return &.{};
            var out: std.ArrayList(contract.Hidden) = .empty;
            var cursor: ?[]const u8 = null;
            var pages: u32 = 0;
            while (pages < max_comment_pages) : (pages += 1) {
                var vars: std.json.ObjectMap = .empty;
                try vars.put(arena, "o", .{ .string = self.repo.owner });
                try vars.put(arena, "r", .{ .string = self.repo.name });
                try vars.put(arena, "c", if (cursor) |c| .{ .string = c } else .null);
                var obj: std.json.ObjectMap = .empty;
                try obj.put(arena, "query", .{ .string = hidden_query });
                try obj.put(arena, "variables", .{ .object = vars });
                // A read: not from the write budget.
                const query: Value = .{ .object = obj };
                const payload = try std.json.Stringify.valueAlloc(arena, query, .{});
                const r = try self.sendRequest(arena, .POST, "graphql", payload);
                const v = try self.parse(arena, "graphql", r.body);
                const page = field(field(field(v, "data"), "repository"), "issues") orelse
                    return self.fail(error.BadResponse, "graphql: no issues", .{});
                if (field(page, "nodes")) |ns| if (ns == .array) for (ns.array.items) |n| {
                    const number = int(field(n, "number")) orelse continue;
                    const cs = field(field(n, "comments"), "nodes") orelse continue;
                    if (cs != .array) continue;
                    for (cs.array.items) |c| {
                        if (!(boolOf(field(c, "isMinimized")) orelse false)) continue;
                        const id = int(field(c, "databaseId")) orelse continue;
                        try out.append(arena, .{
                            .number = number,
                            .comment = id,
                            .reason = str(field(c, "minimizedReason")),
                        });
                    }
                };
                const info = field(page, "pageInfo");
                if (!(boolOf(field(info, "hasNextPage")) orelse false)) break;
                cursor = str(field(info, "endCursor")) orelse break;
            }
            return out.items;
        }

        /// Gitea's issue assets; GitHub has no API for it (null).
        pub fn uploadImage(
            self: *Self,
            arena: Allocator,
            number: u64,
            image: contract.Image,
        ) Error!?[]const u8 {
            if (self.dialect == .github) return null;
            if (!@hasDecl(T, "upload")) return null;
            const boundary = "issuez-mirror-0f3a9c2e7b";
            var body: std.ArrayList(u8) = .empty;
            try body.print(arena, "--" ++ boundary ++ "\r\n" ++
                "Content-Disposition: form-data; name=\"attachment\"; filename=\"{s}\"\r\n" ++
                "Content-Type: {s}\r\n\r\n", .{ safeName(image.name), image.media_type });
            try body.appendSlice(arena, image.data);
            try body.appendSlice(arena, "\r\n--" ++ boundary ++ "--\r\n");
            const target = try self.path(arena, "/issues/{d}/assets", .{number});
            try self.write();
            const r = self.transport.upload(
                arena,
                target,
                "multipart/form-data; boundary=" ++ boundary,
                body.items,
            ) catch |err| {
                self.problem_from_transport = true;
                return err;
            };
            const ok = try self.answer(arena, target, r);
            const v = try self.parse(arena, target, ok.body);
            return str(field(v, "browser_download_url")) orelse
                self.fail(error.BadResponse, "{s}: no browser_download_url", .{target});
        }

        pub fn download(self: *Self, arena: Allocator, url: []const u8, max: u64) Error![]const u8 {
            if (!@hasDecl(T, "download")) return self.fail(error.NotFound, "can't download", .{});
            return self.transport.download(arena, url, max) catch |err| {
                self.problem_from_transport = true;
                return err;
            };
        }

        pub fn milestones(self: *Self, arena: Allocator) Error![]const contract.Milestone {
            const first = try self.dialectPath(
                arena,
                "/milestones?state=all&per_page=100",
                "/milestones?state=all&limit=50",
                .{},
            );
            var out: std.ArrayList(contract.Milestone) = .empty;
            for (try self.all(arena, first)) |m| try out.append(arena, try self.milestoneOf(m));
            return out.items;
        }

        fn milestoneOf(self: *Self, m: Value) Error!contract.Milestone {
            const id = int(field(m, switch (self.dialect) {
                .github => "number",
                .gitea => "id",
            })) orelse return self.fail(error.BadResponse, "a milestone without id", .{});
            const due = str(field(m, "due_on"));
            return .{
                .id = id,
                .title = str(field(m, "title")) orelse "",
                .description = str(field(m, "description")) orelse "",
                .due = if (due) |d| if (d.len >= 10) d[0..10] else null else null,
                .state = if (std.mem.eql(u8, str(field(m, "state")) orelse "", "closed"))
                    .closed
                else
                    .open,
                .updated = if (self.time("milestone", field(m, "updated_at"))) |t|
                    t.seconds
                else |_|
                    0,
            };
        }

        fn milestoneBody(arena: Allocator, p: contract.MilestonePatch) Error!Value {
            var obj: std.json.ObjectMap = .empty;
            if (p.title) |t| try obj.put(arena, "title", .{ .string = t });
            if (p.description) |d| try obj.put(arena, "description", .{ .string = d });
            // Noon UTC: the same day in every forge's time zone.
            if (p.due) |d| try obj.put(arena, "due_on", if (d.len == 0) .null else .{
                .string = try std.fmt.allocPrint(arena, "{s}T12:00:00Z", .{d}),
            });
            if (p.state) |st| try obj.put(arena, "state", .{ .string = @tagName(st) });
            return .{ .object = obj };
        }

        pub fn createMilestone(
            self: *Self,
            arena: Allocator,
            p: contract.MilestonePatch,
        ) Error!contract.Milestone {
            const target = try self.repoPath(arena, "/milestones");
            const r = try self.send(arena, .POST, target, try milestoneBody(arena, p));
            self.milestone_ids = null;
            return self.milestoneOf(try self.parse(arena, target, r.body));
        }

        pub fn editMilestone(
            self: *Self,
            arena: Allocator,
            id: u64,
            p: contract.MilestonePatch,
        ) Error!void {
            const target = try self.path(arena, "/milestones/{d}", .{id});
            _ = try self.send(arena, .PATCH, target, try milestoneBody(arena, p));
            self.milestone_ids = null;
        }

        /// GitHub's milestone number, Gitea's milestone ID; made when missing.
        fn milestoneId(self: *Self, arena: Allocator, title: []const u8) Error!u64 {
            const key = switch (self.dialect) {
                .github => "number",
                .gitea => "id",
            };
            if (self.milestone_ids == null) {
                var map: std.StringHashMapUnmanaged(u64) = .empty;
                const first = try self.dialectPath(
                    arena,
                    "/milestones?state=all&per_page=100",
                    "/milestones?state=all&limit=50",
                    .{},
                );
                for (try self.all(arena, first)) |m| {
                    const t = str(field(m, "title")) orelse continue;
                    try map.put(arena, t, int(field(m, key)) orelse 0);
                }
                self.milestone_ids = map;
            }
            if (self.milestone_ids.?.get(title)) |known| return known;
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "title", .{ .string = title });
            const target = try self.repoPath(arena, "/milestones");
            const r = try self.send(arena, .POST, target, .{ .object = obj });
            const id = int(field(try self.parse(arena, target, r.body), key)) orelse 0;
            try self.milestone_ids.?.put(arena, try arena.dupe(u8, title), id);
            return id;
        }

        fn strings(arena: Allocator, list: []const []const u8) Allocator.Error!Value {
            var a: std.json.Array = .init(arena);
            for (list) |x| try a.append(.{ .string = x });
            return .{ .array = a };
        }

        fn numbers(arena: Allocator, list: []const u64) Allocator.Error!Value {
            var a: std.json.Array = .init(arena);
            for (list) |x| try a.append(.{ .integer = @intCast(x) });
            return .{ .array = a };
        }

        fn madeIssue(
            self: *Self,
            arena: Allocator,
            target: []const u8,
            body: []const u8,
        ) Error!contract.Made {
            const v = try self.parse(arena, target, body);
            return .{
                .number = int(field(v, "number")) orelse
                    return self.fail(error.BadResponse, "{s}: no number in the answer", .{target}),
                .id = int(field(v, "id")),
                .updated = self.time(target, field(v, "updated_at")) catch null,
                .author = self.authorOf(target, v),
                .observed = if (field(v, "created_at") != null and field(v, "title") != null and
                    field(v, "state") != null and field(v, "body") != null)
                    try self.decodeIssue(arena, target, v)
                else
                    null,
            };
        }

        /// Who wrote what a write made, when the answer says.
        fn authorOf(self: *Self, target: []const u8, v: Value) ?contract.User {
            const u = field(v, "user") orelse return null;
            if (u != .object) return null;
            return self.decodeUser(target, u) catch null;
        }

        pub fn createIssue(
            self: *Self,
            arena: Allocator,
            n: contract.NewIssue,
        ) Error!contract.Made {
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "title", .{ .string = n.title });
            try obj.put(arena, "body", .{ .string = n.body });
            if (n.assignees.len > 0)
                try obj.put(arena, "assignees", try strings(arena, n.assignees));
            if (n.labels.len > 0) try obj.put(arena, "labels", switch (self.dialect) {
                .github => blk: {
                    // Made first, so they get a colour and not GitHub's guess.
                    _ = try self.labelIds(arena, n.labels);
                    break :blk try strings(arena, n.labels);
                },
                .gitea => try numbers(arena, try self.labelIds(arena, n.labels)),
            });
            if (n.milestone) |m| try obj.put(arena, "milestone", .{
                .integer = @intCast(try self.milestoneId(arena, m)),
            });
            const target = try self.repoPath(arena, "/issues");
            const r = try self.send(arena, .POST, target, .{ .object = obj });
            return self.madeIssue(arena, target, r.body);
        }

        pub fn editIssue(
            self: *Self,
            arena: Allocator,
            number: u64,
            p: contract.IssuePatch,
        ) Error!contract.Made {
            const target = try self.path(arena, "/issues/{d}", .{number});
            var obj: std.json.ObjectMap = .empty;
            if (p.title) |t| try obj.put(arena, "title", .{ .string = t });
            if (p.body) |b| try obj.put(arena, "body", .{ .string = b });
            if (p.state) |st| {
                try obj.put(arena, "state", .{ .string = @tagName(st) });
                if (self.dialect == .github) if (p.state_reason) |sr|
                    try obj.put(arena, "state_reason", .{ .string = @tagName(sr) });
            }
            if (p.assignees) |a| try obj.put(arena, "assignees", try strings(arena, a));
            if (p.milestone) |m| {
                const value: Value = if (m.len != 0)
                    .{ .integer = @intCast(try self.milestoneId(arena, m)) }
                else if (self.dialect == .gitea)
                    .{ .integer = 0 }
                else
                    .null;
                try obj.put(arena, "milestone", value);
            }
            if (p.labels) |l| switch (self.dialect) {
                .github => {
                    _ = try self.labelIds(arena, l);
                    try obj.put(arena, "labels", try strings(arena, l));
                },
                .gitea => {
                    // Gitea replaces labels on their own endpoint.
                    var lo: std.json.ObjectMap = .empty;
                    try lo.put(arena, "labels", try numbers(arena, try self.labelIds(arena, l)));
                    const lt = try std.fmt.allocPrint(arena, "{s}/labels", .{target});
                    _ = try self.send(arena, .PUT, lt, .{ .object = lo });
                },
            };
            if (obj.count() == 0) {
                const r = try self.get(arena, target);
                return self.madeIssue(arena, target, r.body);
            }
            const r = try self.send(arena, .PATCH, target, .{ .object = obj });
            return self.madeIssue(arena, target, r.body);
        }

        /// GitHub's REST API can't delete issues: false, and the caller
        /// closes it instead.
        pub fn deleteIssue(self: *Self, arena: Allocator, number: u64) Error!bool {
            if (self.dialect == .github) return false;
            const target = try self.path(arena, "/issues/{d}", .{number});
            _ = try self.send(arena, .DELETE, target, null);
            return true;
        }

        fn madeComment(
            self: *Self,
            arena: Allocator,
            target: []const u8,
            body: []const u8,
        ) Error!contract.MadeComment {
            const v = try self.parse(arena, target, body);
            return .{
                .id = int(field(v, "id")) orelse
                    return self.fail(error.BadResponse, "{s}: no id in the answer", .{target}),
                .updated = self.time(target, field(v, "updated_at")) catch null,
                .author = self.authorOf(target, v),
                .body = str(field(v, "body")),
            };
        }

        pub fn createComment(
            self: *Self,
            arena: Allocator,
            number: u64,
            body: []const u8,
        ) Error!contract.MadeComment {
            const target = try self.path(arena, "/issues/{d}/comments", .{number});
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "body", .{ .string = body });
            const r = try self.send(arena, .POST, target, .{ .object = obj });
            return self.madeComment(arena, target, r.body);
        }

        pub fn editComment(
            self: *Self,
            arena: Allocator,
            number: u64,
            id: u64,
            body: []const u8,
        ) Error!contract.MadeComment {
            self.dropIssue(number);
            const target = try self.path(arena, "/issues/comments/{d}", .{id});
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "body", .{ .string = body });
            const r = try self.send(arena, .PATCH, target, .{ .object = obj });
            return self.madeComment(arena, target, r.body);
        }

        pub fn deleteComment(self: *Self, arena: Allocator, number: u64, id: u64) Error!void {
            self.dropIssue(number);
            const target = try self.path(arena, "/issues/comments/{d}", .{id});
            _ = try self.send(arena, .DELETE, target, null);
        }

        /// Who changed what and when, oldest first; events of kinds a
        /// mirror doesn't use are left out.
        pub fn timeline(self: *Self, arena: Allocator, number: u64) Error![]const contract.Event {
            const first = try self.dialectPath(
                arena,
                "/issues/{d}/timeline?per_page=100",
                "/issues/{d}/timeline?limit=50",
                .{number},
            );
            var out: std.ArrayList(contract.Event) = .empty;
            for (try self.all(arena, first)) |e| {
                const name = str(field(e, switch (self.dialect) {
                    .github => "event",
                    .gitea => "type",
                })) orelse continue;
                const kind = eventKind(name);
                if (kind == .other) continue;
                const actor = field(e, switch (self.dialect) {
                    .github => "actor",
                    .gitea => "user",
                });
                try out.append(arena, .{
                    .kind = kind,
                    .actor = try self.decodeUser(first, actor),
                    .time = self.time(first, field(e, "created_at")) catch continue,
                    .commit = str(field(e, "commit_id")) orelse str(field(e, "ref_commit_sha")),
                });
            }
            return out.items;
        }

        fn reactionPath(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
        ) Allocator.Error![]const u8 {
            return if (comment) |c|
                self.path(arena, "/issues/comments/{d}/reactions", .{c})
            else
                self.path(arena, "/issues/{d}/reactions", .{number});
        }

        fn reactionsTarget(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
        ) Allocator.Error![]const u8 {
            const base = try self.reactionPath(arena, number, comment);
            return std.fmt.allocPrint(arena, "{s}{s}", .{ base, switch (self.dialect) {
                .github => "?per_page=100",
                .gitea => "",
            } });
        }

        pub fn reactions(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
        ) Error![]const contract.Reaction {
            const first = try self.reactionsTarget(arena, number, comment);
            var out: std.ArrayList(contract.Reaction) = .empty;
            for (try self.all(arena, first)) |v| {
                const content = str(field(v, "content")) orelse continue;
                try out.append(arena, .{
                    .content = content,
                    .user = try self.decodeUser(first, field(v, "user")),
                    .id = int(field(v, "id")),
                });
            }
            return out.items;
        }

        pub fn react(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
            content: []const u8,
        ) Error!void {
            // A comment's: its issue's list counts them.
            self.dropIssue(number);
            var obj: std.json.ObjectMap = .empty;
            try obj.put(arena, "content", .{ .string = content });
            _ = try self.send(arena, .POST, try self.reactionPath(arena, number, comment), .{
                .object = obj,
            });
        }

        pub fn unreact(
            self: *Self,
            arena: Allocator,
            number: u64,
            comment: ?u64,
            content: []const u8,
        ) Error!void {
            self.dropIssue(number);
            const base = try self.reactionPath(arena, number, comment);
            switch (self.dialect) {
                .gitea => {
                    var obj: std.json.ObjectMap = .empty;
                    try obj.put(arena, "content", .{ .string = content });
                    _ = try self.send(arena, .DELETE, base, .{ .object = obj });
                },
                .github => {
                    // By the reaction's ID: the account's own of this kind.
                    const me_ = try self.me(arena);
                    for (try self.reactions(arena, number, comment)) |r| {
                        if (!std.mem.eql(u8, r.content, content)) continue;
                        if (!std.ascii.eqlIgnoreCase(r.user.login, me_.login)) continue;
                        const id = r.id orelse continue;
                        const t = try std.fmt.allocPrint(arena, "{s}/{d}", .{ base, id });
                        _ = try self.send(arena, .DELETE, t, null);
                    }
                },
            }
        }

        pub fn blockedBy(self: *Self, arena: Allocator, number: u64) Error![]const u64 {
            const first = try self.dialectPath(
                arena,
                "/issues/{d}/dependencies/blocked_by?per_page=100",
                "/issues/{d}/dependencies?limit=50",
                .{number},
            );
            var out: std.ArrayList(u64) = .empty;
            const list = self.all(arena, first) catch |err| switch (err) {
                // An instance without dependencies.
                error.NotFound => return out.items,
                else => |e| return e,
            };
            for (list) |v| {
                if (!try self.sameRepository(arena, v)) continue;
                if (int(field(v, "number"))) |n| try out.append(arena, n);
            }
            return out.items;
        }

        pub fn children(self: *Self, arena: Allocator, number: u64) Error!?[]const u64 {
            if (self.dialect == .gitea) return null;
            const first = try self.path(arena, "/issues/{d}/sub_issues?per_page=100", .{number});
            var out: std.ArrayList(u64) = .empty;
            for (try self.all(arena, first)) |v| {
                if (!try self.sameRepository(arena, v)) continue;
                if (int(field(v, "number"))) |n| try out.append(arena, n);
            }
            return out.items;
        }

        fn sameRepository(self: *const Self, arena: Allocator, v: Value) Error!bool {
            const full_name = try repoPathOf(arena, v) orelse return false;
            const want = try std.fmt.allocPrint(arena, "{s}/{s}", .{
                self.repo.owner, self.repo.name,
            });
            return std.ascii.eqlIgnoreCase(full_name, want);
        }

        pub fn link(self: *Self, arena: Allocator, l: contract.Link, add: bool) Error!void {
            self.dropIssue(l.other);
            // `replace_parent` takes the child from whichever parent has it.
            if (l.kind == .child and add) self.dropWhere(null, "/sub_issues");
            var obj: std.json.ObjectMap = .empty;
            switch (self.dialect) {
                .github => {
                    const id = l.other_id orelse
                        return self.fail(error.Rejected, "#{d}: no ID", .{l.other});
                    switch (l.kind) {
                        .child => {
                            try obj.put(arena, "sub_issue_id", .{ .integer = @intCast(id) });
                            // A child has one parent: this one now.
                            if (add) try obj.put(arena, "replace_parent", .{ .bool = true });
                            const t = if (add)
                                try self.path(arena, "/issues/{d}/sub_issues", .{l.number})
                            else
                                try self.path(arena, "/issues/{d}/sub_issue", .{l.number});
                            const m: contract.Method = if (add) .POST else .DELETE;
                            _ = try self.send(arena, m, t, .{ .object = obj });
                        },
                        .blocked_by => if (add) {
                            try obj.put(arena, "issue_id", .{ .integer = @intCast(id) });
                            const t = try self.path(
                                arena,
                                "/issues/{d}/dependencies/blocked_by",
                                .{l.number},
                            );
                            _ = try self.send(arena, .POST, t, .{ .object = obj });
                        } else {
                            const t = try self.path(
                                arena,
                                "/issues/{d}/dependencies/blocked_by/{d}",
                                .{ l.number, id },
                            );
                            _ = try self.send(arena, .DELETE, t, null);
                        },
                    }
                },
                .gitea => {
                    // Forgejo has no sub-issues: a parent depends on its child.
                    try obj.put(arena, "owner", .{ .string = self.repo.owner });
                    try obj.put(arena, "repo", .{ .string = self.repo.name });
                    try obj.put(arena, "index", .{ .integer = @intCast(l.other) });
                    const t = try self.path(arena, "/issues/{d}/dependencies", .{l.number});
                    _ = try self.send(arena, if (add) .POST else .DELETE, t, .{ .object = obj });
                },
            }
        }

        pub fn commitMessage(self: *Self, arena: Allocator, sha: []const u8) Error!?[]const u8 {
            for (sha) |c| if (!std.ascii.isHex(c)) return null;
            const target = try self.dialectPath(arena, "/commits/{s}", "/git/commits/{s}", .{sha});
            const r = self.get(arena, target) catch |err| switch (err) {
                error.NotFound => return null,
                else => |e| return e,
            };
            const v = try self.parse(arena, target, r.body);
            return str(field(field(v, "commit"), "message"));
        }

        pub fn createdBy(
            self: *Self,
            arena: Allocator,
            login: []const u8,
            since: contract.Time,
        ) Error![]const contract.Issue {
            const when = try isoTime(arena, @max(since.seconds, 0));
            const first = try self.dialectPath(
                arena,
                "/issues?state=all&creator={f}&since={s}&per_page=100",
                "/issues?state=all&type=issues&created_by={f}&since={s}&limit=50",
                .{ pathPart(login), when },
            );
            var out: std.ArrayList(contract.Issue) = .empty;
            for (try self.all(arena, first)) |v| {
                const i = try self.decodeIssue(arena, first, v);
                if (!i.pull_request) try out.append(arena, i);
            }
            return out.items;
        }

        fn decodeIssue(
            self: *Self,
            arena: Allocator,
            target: []const u8,
            v: Value,
        ) Error!contract.Issue {
            if (v != .object)
                return self.fail(error.BadResponse, "{s}: an issue isn't an object", .{target});
            const number = int(field(v, "number")) orelse
                return self.fail(error.BadResponse, "{s}: an issue without number", .{target});
            const state_text = str(field(v, "state")) orelse "open";
            const closed = std.mem.eql(u8, state_text, "closed");
            const state: contract.State = if (closed) .closed else .open;
            var labels: std.ArrayList([]const u8) = .empty;
            if (field(v, "labels")) |ls| if (ls == .array) for (ls.array.items) |l| {
                if (str(field(l, "name"))) |name| try labels.append(arena, name);
            };
            var assignees: std.ArrayList(contract.User) = .empty;
            if (field(v, "assignees")) |as| if (as == .array) for (as.array.items) |a| {
                try assignees.append(arena, try self.decodeUser(target, a));
            };
            if (assignees.items.len == 0) if (field(v, "assignee")) |a| if (a == .object)
                try assignees.append(arena, try self.decodeUser(target, a));
            const pr = if (field(v, "pull_request")) |p| p != .null else false;
            const closed_by = if (field(v, "closed_by")) |c| if (c == .object)
                try self.decodeUser(target, c)
            else
                null else null;
            return .{
                .number = number,
                .title = str(field(v, "title")) orelse "",
                .body = str(field(v, "body")) orelse "",
                .state = state,
                .state_reason = if (str(field(v, "state_reason"))) |r|
                    std.meta.stringToEnum(contract.StateReason, r)
                else
                    null,
                .author = try self.decodeUser(target, field(v, "user")),
                .closed_by = closed_by,
                .created = try self.time(target, field(v, "created_at")),
                .updated = self.time(target, field(v, "updated_at")) catch null,
                .closed = if (state == .closed) self.time(target, field(v, "closed_at")) catch
                    null else null,
                .labels = labels.items,
                .assignees = assignees.items,
                .milestone = if (field(v, "milestone")) |m| str(field(m, "title")) else null,
                .pull_request = pr,
                .comments = if (int(field(v, "comments"))) |n| std.math.cast(u32, n) else null,
                .repo_path = try repoPathOf(arena, v),
                .reactions = reactionCount(v),
                .relations = relationCount(v),
                .id = int(field(v, "id")),
                .locked = switch (self.dialect) {
                    .github => boolOf(field(v, "locked")),
                    .gitea => boolOf(field(v, "is_locked")),
                },
                .lock_reason = str(field(v, "active_lock_reason")),
            };
        }

        /// Its conversation locked (`on`), with a reason where the forge
        /// takes one (GitHub only its own four), or unlocked.
        pub fn lock(
            self: *Self,
            arena: Allocator,
            number: u64,
            on: bool,
            reason: ?[]const u8,
        ) Error!void {
            const t = try self.path(arena, "/issues/{d}/lock", .{number});
            if (!on) return self.lockSent(self.send(arena, .DELETE, t, null));
            var obj: std.json.ObjectMap = .empty;
            if (reason) |r| switch (self.dialect) {
                .github => for (github_lock_reasons) |ok| {
                    if (std.ascii.eqlIgnoreCase(r, ok)) {
                        try obj.put(arena, "lock_reason", .{ .string = ok });
                        break;
                    }
                },
                .gitea => try obj.put(arena, "reason", .{ .string = r }),
            };
            return self.lockSent(self.send(arena, .PUT, t, .{ .object = obj }));
        }

        /// Forgejo answers 409 to locking a locked issue, or unlocking an
        /// unlocked one: it is that way already.
        fn lockSent(self: *const Self, sent: Error!contract.Response) Error!void {
            _ = sent catch |err| {
                if (err == error.BadResponse and self.status == 409) return;
                return err;
            };
        }

        fn decodeUser(self: *Self, target: []const u8, v: ?Value) Error!contract.User {
            const u = v orelse return ghost;
            if (u != .object) return ghost;
            const login = str(field(u, "login")) orelse
                return self.fail(error.BadResponse, "{s}: a user without login", .{target});
            const name_key = switch (self.dialect) {
                .github => "name",
                .gitea => "full_name",
            };
            return .{
                .login = login,
                .id = int(field(u, "id")),
                .name = nonEmpty(str(field(u, name_key))),
                .email = nonEmpty(str(field(u, "email"))),
            };
        }

        fn time(self: *Self, target: []const u8, v: ?Value) Error!contract.Time {
            const text = str(v) orelse
                return self.fail(error.BadResponse, "{s}: a time is missing", .{target});
            return contract.Time.parse(text) catch
                self.fail(error.BadResponse, "{s}: not a time: {s}", .{ target, snippet(text) });
        }
    };
}

/// `owner/name` of the repository an issue is in: GitHub's
/// `repository_url` ends with it, Gitea's `repository.full_name` is it.
fn repoPathOf(arena: Allocator, v: Value) Allocator.Error!?[]const u8 {
    if (str(field(field(v, "repository"), "full_name"))) |f| return f;
    const url = str(field(v, "repository_url")) orelse return null;
    const marker = "/repos/";
    const at = std.mem.find(u8, url, marker) orelse return null;
    return try arena.dupe(u8, url[at + marker.len ..]);
}

const hidden_query =
    \\query($o: String!, $r: String!, $c: String) {
    \\  repository(owner: $o, name: $r) { issues(first: 100, after: $c) {
    \\    pageInfo { hasNextPage endCursor }
    \\    nodes { number comments(last: 100) { nodes { databaseId isMinimized minimizedReason } } }
    \\  } }
    \\}
;

const editors_query =
    \\query($o: String!, $r: String!, $n: Int!) {
    \\  repository(owner: $o, name: $r) { issue(number: $n) {
    \\    editor { login }
    \\    comments(last: 100) { nodes { databaseId editor { login } } }
    \\  } }
    \\}
;

/// A file name for a multipart header: no quotes, no line breaks.
fn safeName(name: []const u8) []const u8 {
    for (name) |c| if (c == '"' or c == '\\' or c < 0x20) return "image";
    return name;
}

/// GitHub's `reactions.total_count` on issues and comments.
fn reactionCount(v: Value) ?u32 {
    const n = int(field(field(v, "reactions"), "total_count")) orelse return null;
    return std.math.cast(u32, n);
}

/// GitHub's `issue_dependencies_summary.blocked_by` and
/// `sub_issues_summary.total`, when it gives both.
fn relationCount(v: Value) ?u32 {
    const b = int(field(field(v, "issue_dependencies_summary"), "blocked_by")) orelse return null;
    const c = int(field(field(v, "sub_issues_summary"), "total")) orelse return null;
    return std.math.cast(u32, b + c);
}

/// The kind of change a timeline event of either forge records.
fn eventKind(name: []const u8) contract.Event.Kind {
    const map = [_]struct { []const u8, contract.Event.Kind }{
        // GitHub
        .{ "renamed", .title },          .{ "closed", .state },
        .{ "reopened", .state },         .{ "labeled", .labels },
        .{ "unlabeled", .labels },       .{ "assigned", .assignees },
        .{ "unassigned", .assignees },   .{ "milestoned", .milestone },
        .{ "demilestoned", .milestone },
        // Gitea and Forgejo
        .{ "change_title", .title },
        .{ "close", .state },            .{ "reopen", .state },
        .{ "label", .labels },           .{ "assignees", .assignees },
        .{ "milestone", .milestone },
    };
    for (map) |m| if (std.mem.eql(u8, m[0], name)) return m[1];
    return .other;
}

/// Who a GitHub Actions run's own token (`GITHUB_TOKEN`) writes as.
/// `2024-05-01T12:30:00Z`, for `since=`.
fn isoTime(arena: Allocator, seconds: i64) Allocator.Error![]const u8 {
    const t = IsoDate{ .time = seconds, .tz = 0, .rfc3339 = true };
    const text = try std.fmt.allocPrint(arena, "{f}", .{t});
    // "+00:00" would need escaping in a query.
    return std.fmt.allocPrint(arena, "{s}Z", .{text[0 .. text.len - "+00:00".len]});
}

/// GitHub's 422 lists what it refused in `errors`.
fn validationText(arena: Allocator, body: []const u8, message: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch return message;
    const errs = field(v, "errors") orelse return message;
    if (errs != .array or errs.array.items.len == 0) return message;
    const e = errs.array.items[0];
    const what = str(field(e, "message")) orelse str(field(e, "code")) orelse return message;
    const f = str(field(e, "field")) orelse "";
    return std.fmt.allocPrint(arena, "{s} ({s} {s})", .{ message, f, what }) catch message;
}

/// Who wrote what a deleted account wrote, as GitHub shows it.
pub const ghost: contract.User = .{ .login = "ghost" };

/// The variable a token for `repo` goes in.
pub fn signInVar(repo: contract.Repository) []const u8 {
    return switch (repo.forge) {
        .github => if (std.ascii.eqlIgnoreCase(repo.host, "github.com"))
            "GH_TOKEN"
        else
            "GH_ENTERPRISE_TOKEN",
        .gitea, .forgejo => "GITEA_TOKEN",
    };
}

fn resetText(arena: Allocator, r: contract.Response) []const u8 {
    if (r.retry_after) |s|
        return std.fmt.allocPrint(arena, " (try again in {d} s)", .{s}) catch "";
    const at = r.rate_limit_reset orelse return "";
    const utc: IsoDate = .{ .time = at, .tz = 0 };
    return std.fmt.allocPrint(arena, " (resets at {f})", .{utc}) catch "";
}

/// The reasons GitHub takes for a lock.
const github_lock_reasons = [_][]const u8{ "off-topic", "too heated", "resolved", "spam" };

fn boolOf(v: ?Value) ?bool {
    const x = v orelse return null;
    return if (x == .bool) x.bool else null;
}

fn field(v: ?Value, key: []const u8) ?Value {
    const o = v orelse return null;
    if (o != .object) return null;
    const x = o.object.get(key) orelse return null;
    return if (x == .null) null else x;
}

fn str(v: ?Value) ?[]const u8 {
    const x = v orelse return null;
    return if (x == .string) x.string else null;
}

fn int(v: ?Value) ?u64 {
    const x = v orelse return null;
    return switch (x) {
        .integer => |i| std.math.cast(u64, i),
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch null,
        else => null,
    };
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const x = s orelse return null;
    return if (std.mem.trim(u8, x, " \t").len == 0) null else x;
}

/// The API's `message`, or the start of the body.
fn errorMessage(arena: Allocator, body: []const u8) []const u8 {
    const v = std.json.parseFromSliceLeaky(Value, arena, body, .{}) catch blk: {
        // Codeberg's rate limit answers with two documents, one per line.
        const end = std.mem.findScalar(u8, body, '\n') orelse body.len;
        const line = std.mem.trim(u8, body[0..end], " \r");
        break :blk std.json.parseFromSliceLeaky(Value, arena, line, .{}) catch return snippet(body);
    };
    return str(field(v, "message")) orelse snippet(body);
}

fn snippet(s: []const u8) []const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return t[0..@min(t.len, 200)];
}

/// A login in a URL path: percent-encoded beyond the unreserved bytes
/// (GitHub's bots are `name[bot]`).
fn pathPart(s: []const u8) PathPart {
    return .{ .s = s };
}

const PathPart = struct {
    s: []const u8,
    pub fn format(p: PathPart, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (p.s) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~' => try w.writeByte(c),
            else => try w.print("%{X:0>2}", .{c}),
        };
    }
};

/// Answers by target, for tests: what a recorded API session returned.
pub const FixtureTransport = struct {
    pub const Error = contract.SourceError;

    answers: []const Answer,
    requests: std.ArrayList([]const u8) = .empty,
    bodies: std.ArrayList([]const u8) = .empty,

    pub const Answer = struct { target: []const u8, response: contract.Response };

    pub fn get(
        self: *FixtureTransport,
        arena: Allocator,
        target: []const u8,
    ) Error!contract.Response {
        try self.requests.append(arena, target);
        for (self.answers) |a| if (std.mem.eql(u8, a.target, target)) return a.response;
        return .{ .status = 404, .body = "{\"message\":\"Not Found\"}" };
    }

    /// Writes: `METHOD target` in `requests`, the body in `bodies`; the
    /// answer is the one for `METHOD target`.
    pub fn send(
        self: *FixtureTransport,
        arena: Allocator,
        method: contract.Method,
        target: []const u8,
        body: ?[]const u8,
    ) Error!contract.Response {
        const key = try std.fmt.allocPrint(arena, "{t} {s}", .{ method, target });
        try self.requests.append(arena, key);
        try self.bodies.append(arena, body orelse "");
        for (self.answers) |a| if (std.mem.eql(u8, a.target, key)) return a.response;
        return .{ .status = 404, .body = "{\"message\":\"Not Found\"}" };
    }

    pub fn upload(
        self: *FixtureTransport,
        arena: Allocator,
        target: []const u8,
        content_type: []const u8,
        body: []const u8,
    ) Error!contract.Response {
        _ = content_type;
        return self.send(arena, .POST, target, body);
    }

    pub fn download(
        self: *FixtureTransport,
        arena: Allocator,
        url: []const u8,
        max: u64,
    ) Error![]const u8 {
        const r = try self.get(arena, url);
        if (r.status != 200) return error.NotFound;
        if (r.body.len > max) return error.Rejected;
        return r.body;
    }

    pub fn problem(self: *const FixtureTransport) []const u8 {
        _ = self;
        return "fixture";
    }
};

const testing = std.testing;

test "GitHub: pages, PRs, users, closed_by" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{
            .target = "repos/octo/demo/issues?state=all&per_page=100&sort=created&direction=asc",
            .response = .{
                .status = 200,
                .body = @embedFile("testdata/github_issues_1.json"),
                .next = "https://api.github.com/repositories/1/issues?page=2&after=x",
            },
        },
        .{
            .target = "https://api.github.com/repositories/1/issues?page=2&after=x",
            .response = .{ .status = 200, .body = "[]" },
        },
        .{
            .target = "repos/octo/demo/issues/2/comments?per_page=100",
            .response = .{ .status = 200, .body = @embedFile("testdata/github_comments_2.json") },
        },
        .{
            .target = "users/octocat",
            .response = .{
                .status = 200,
                .body = "{\"login\":\"octocat\",\"id\":583231," ++
                    "\"name\":\"The Octocat\",\"email\":null}",
            },
        },
        .{
            .target = "users/dependabot%5Bbot%5D",
            .response = .{
                .status = 200,
                .body = "{\"login\":\"dependabot[bot]\",\"id\":49699333}",
            },
        },
    } };
    var src = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:octo/demo"));
    contract.assertSource(@TypeOf(src));
    const page = try src.issues(arena, .{ .state = .all });
    try testing.expectEqual(@as(usize, 3), page.issues.len);
    const first = page.issues[0];
    try testing.expectEqual(@as(u64, 1), first.number);
    try testing.expectEqualStrings("Crash on start", first.title);
    try testing.expectEqualStrings("It crashes.\n\nEvery time.", first.body);
    try testing.expectEqualStrings("octocat", first.author.login);
    try testing.expectEqual(@as(?u64, 583231), first.author.id);
    try testing.expect(first.author.name == null);
    try testing.expectEqualSlices(u8, "bug", first.labels[0]);
    try testing.expectEqualStrings("help wanted", first.labels[1]);
    try testing.expectEqual(@as(usize, 2), first.assignees.len);
    try testing.expectEqualStrings("hubot", first.assignees[1].login);
    try testing.expectEqualStrings("v1.0", first.milestone.?);
    try testing.expectEqual(contract.State.open, first.state);
    try testing.expectEqual(@as(i64, 1_704_103_200), first.created.seconds);
    const second = page.issues[1];
    try testing.expectEqual(contract.State.closed, second.state);
    try testing.expectEqual(contract.StateReason.not_planned, second.state_reason.?);
    try testing.expectEqualStrings("hubot", second.closed_by.?.login);
    try testing.expect(second.closed != null);
    try testing.expectEqualStrings("", second.body);
    try testing.expect(page.issues[2].pull_request);
    const page2 = try src.issues(arena, .{ .state = .all, .cursor = page.next });
    try testing.expectEqual(@as(usize, 0), page2.issues.len);
    try testing.expect(page2.next == null);

    const cs = try src.comments(arena, 2);
    try testing.expectEqual(@as(usize, 2), cs.len);
    try testing.expectEqual(@as(u64, 1001), cs[0].id);
    try testing.expectEqualStrings("Same here", cs[0].body);
    try testing.expectEqualStrings("ghost", cs[1].author.login);

    const u = (try src.user(arena, "octocat")).?;
    try testing.expectEqualStrings("The Octocat", u.name.?);
    try testing.expect(u.email == null);
    try testing.expectEqual(@as(?u64, 49699333), (try src.user(arena, "dependabot[bot]")).?.id);
    try testing.expect(try src.user(arena, "nobody") == null);

    try testing.expectError(error.NotFound, src.issue(arena, 99));
    try testing.expect(std.mem.find(u8, src.problem(), "issues/99") != null);
}

test errorMessage {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const two = "{\"message\":\"limited\"}\n{\"message\":\"\"}\n";
    try testing.expectEqualStrings("limited", errorMessage(a, two));
    try testing.expectEqualStrings("<html>", errorMessage(a, "<html>"));
}

test "GitHub: errors by status" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/octo/demo", .response = .{
            .status = 401,
            .body = "{\"message\":\"Bad credentials\"}",
        } },
        .{ .target = "repos/octo/demo/issues/1", .response = .{
            .status = 403,
            .body = "{\"message\":\"API rate limit exceeded for user\"}",
            .rate_limit_remaining = 0,
            .rate_limit_reset = 1_800_000_000,
        } },
        .{ .target = "repos/octo/demo/issues/2", .response = .{
            .status = 403,
            .body = "{\"message\":\"Resource not accessible\"}",
        } },
        .{ .target = "repos/octo/demo/issues/3", .response = .{ .status = 200, .body = "<html>" } },
        .{ .target = "repos/octo/demo/issues/4", .response = .{ .status = 502, .body = "" } },
    } };
    var src = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:octo/demo"));
    try testing.expectError(error.NotSignedIn, src.check(arena));
    try testing.expect(std.mem.find(u8, src.problem(), "GH_TOKEN") != null);
    try testing.expect(std.mem.find(u8, src.problem(), "git issue auth login") != null);
    try testing.expectError(error.RateLimited, src.issue(arena, 1));
    const reset = "resets at 2027-01-15 08:00:00 +0000";
    try testing.expect(std.mem.find(u8, src.problem(), reset) != null);
    try testing.expectError(error.Forbidden, src.issue(arena, 2));
    try testing.expectError(error.BadResponse, src.issue(arena, 3));
    try testing.expectError(error.BadResponse, src.issue(arena, 4));
}

test "me: forbidden user lookup does not identify a bot" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{.{ .target = "user", .response = .{
        .status = 403,
        .body = "{\"message\":\"Resource not accessible by integration\"}",
    } }} };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    try testing.expectError(error.Forbidden, gh.me(arena));
    var gt = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    try testing.expectError(error.Forbidden, gt.me(arena));
}

test "Gitea: an empty list may be null (Codeberg's reactions)" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{
            .target = "repos/o/r/issues/41/reactions",
            .response = .{ .status = 200, .body = "null\n" },
        },
        .{
            .target = "repos/o/r/issues/41/comments",
            .response = .{ .status = 200, .body = "null" },
        },
    } };
    var gt = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    try testing.expectEqual(@as(usize, 0), (try gt.reactions(arena, 41, null)).len);
    try testing.expectEqual(@as(usize, 0), (try gt.comments(arena, 41)).len);
}

test "git refs by the API: a namespace's only, none where Gitea has none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{
            .target = "repos/o/r/git/refs/issues",
            .response = .{ .status = 200, .body =
            \\[{"ref":"refs/issues/a","object":{"sha":"aa"}},
            \\ {"ref":"refs/issuesx/b","object":{"sha":"bb"}}]
            },
        },
        .{
            .target = "repos/o/r/git/matching-refs/milestones?per_page=100",
            .response = .{ .status = 200, .body =
            \\[{"ref":"refs/milestones/m","object":{"sha":"cc"}}]
            },
        },
    } };
    var gt = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    const got = try gt.refs(arena, "issues");
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("refs/issues/a", got[0].name);
    try testing.expectEqualStrings("aa", got[0].sha);
    try testing.expectEqual(@as(usize, 0), (try gt.refs(arena, "attachments")).len);
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    try testing.expectEqualStrings("cc", (try gh.refs(arena, "milestones"))[0].sha);
    // No prefetch over a transport that reads one by one.
    try testing.expect(!gt.readsAtOnce());
}

test "issues since a time: GitHub's and Gitea's since=" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{
            .target = "repos/o/r/issues?state=all&per_page=100&sort=created&direction=asc" ++
                "&since=2027-01-15T08:00:00Z",
            .response = .{ .status = 200, .body = "[]" },
        },
        .{
            .target = "repos/o/r/issues?state=all&type=issues&limit=50&since=2027-01-15T08:00:00Z",
            .response = .{ .status = 200, .body = "[]" },
        },
    } };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    const a = try gh.issues(arena, .{ .state = .all, .since = 1_800_000_000 });
    try testing.expectEqual(@as(usize, 0), a.issues.len);
    var gt = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    const b = try gt.issues(arena, .{ .state = .all, .since = 1_800_000_000 });
    try testing.expectEqual(@as(usize, 0), b.issues.len);
}

test "Gitea: issues with their users, comments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/owner/proj", .response = .{ .status = 200, .body = "{\"id\":5}" } },
        .{ .target = "repos/owner/proj/issues?state=open&type=issues&limit=50", .response = .{
            .status = 200,
            .body = @embedFile("testdata/gitea_issues_1.json"),
        } },
        .{ .target = "repos/owner/proj/issues/7/comments", .response = .{
            .status = 200,
            .body = @embedFile("testdata/gitea_comments_7.json"),
        } },
    } };
    var src = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:owner/proj"));
    contract.assertSource(@TypeOf(src));
    try src.check(arena);
    const page = try src.issues(arena, .{});
    try testing.expectEqual(@as(usize, 2), page.issues.len);
    try testing.expect(page.next == null);
    const i = page.issues[0];
    try testing.expectEqual(@as(u64, 7), i.number);
    try testing.expectEqualStrings("Ada Lovelace", i.author.name.?);
    try testing.expectEqualStrings("ada@noreply.codeberg.org", i.author.email.?);
    try testing.expectEqualStrings("enhancement", i.labels[0]);
    try testing.expectEqualStrings("bob", i.assignees[0].login);
    try testing.expectEqualStrings("1.0", i.milestone.?);
    try testing.expectEqual(@as(i64, 1_704_103_200), i.created.seconds);
    try testing.expectEqual(@as(i16, 60), i.created.offset_minutes);
    try testing.expect(page.issues[1].author.name == null);
    try testing.expectEqual(contract.State.closed, page.issues[1].state);
    const cs = try src.comments(arena, 7);
    try testing.expectEqual(@as(usize, 1), cs.len);
    try testing.expectEqualStrings("Bob", cs[0].author.name.?);
    try testing.expectEqualStrings("Done in **abc**.", cs[0].body);
}

test "GitHub writes: labels made first, milestone by number, state reason" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/o/r/labels?per_page=100", .response = .{
            .status = 200,
            .body = "[{\"id\": 1, \"name\": \"bug\"}]",
        } },
        .{ .target = "POST repos/o/r/labels", .response = .{
            .status = 201,
            .body = "{\"id\": 2, \"name\": \"ui\"}",
        } },
        .{ .target = "repos/o/r/milestones?state=all&per_page=100", .response = .{
            .status = 200,
            .body = "[{\"id\": 77, \"number\": 3, \"title\": \"v1\"}]",
        } },
        .{ .target = "POST repos/o/r/issues", .response = .{
            .status = 201,
            .body = "{\"number\": 12, \"id\": 555, \"updated_at\": \"2024-01-01T00:00:00Z\"}",
        } },
        .{ .target = "PATCH repos/o/r/issues/12", .response = .{
            .status = 200,
            .body = "{\"number\": 12, \"id\": 555}",
        } },
        .{ .target = "POST repos/o/r/issues/12/comments", .response = .{
            .status = 422,
            .body = "{\"message\": \"Validation Failed\", " ++
                "\"errors\": [{\"field\": \"body\", \"code\": \"too_long\"}]}",
        } },
    } };
    var src = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    contract.assertForge(@TypeOf(src));
    const made = try src.createIssue(arena, .{
        .title = "Crash",
        .body = "It crashes.",
        .labels = &.{ "bug", "ui" },
        .assignees = &.{"ada"},
        .milestone = "v1",
    });
    try testing.expectEqual(@as(u64, 12), made.number);
    try testing.expectEqual(@as(?u64, 555), made.id);
    try testing.expectEqualStrings("POST repos/o/r/labels", t.requests.items[1]);
    try testing.expectEqualStrings("{\"name\":\"ui\",\"color\":\"ededed\"}", t.bodies.items[0]);
    const create = t.bodies.items[t.bodies.items.len - 1];
    try testing.expect(std.mem.find(u8, create, "\"labels\":[\"bug\",\"ui\"]") != null);
    try testing.expect(std.mem.find(u8, create, "\"milestone\":3") != null);
    try testing.expect(std.mem.find(u8, create, "\"assignees\":[\"ada\"]") != null);
    _ = try src.editIssue(arena, 12, .{
        .state = .closed,
        .state_reason = .not_planned,
        .milestone = "",
    });
    const patch = t.bodies.items[t.bodies.items.len - 1];
    try testing.expect(std.mem.find(u8, patch, "\"state\":\"closed\"") != null);
    try testing.expect(std.mem.find(u8, patch, "\"state_reason\":\"not_planned\"") != null);
    try testing.expect(std.mem.find(u8, patch, "\"milestone\":null") != null);
    try testing.expectError(error.Rejected, src.createComment(arena, 12, "x"));
    try testing.expect(std.mem.find(u8, src.problem(), "too_long") != null);
    try testing.expect(!try src.deleteIssue(arena, 12));
}

test "Gitea writes: labels by id, on their own endpoint" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/o/r/labels?limit=50", .response = .{
            .status = 200,
            .body = "[{\"id\": 4, \"name\": \"bug\"}]",
        } },
        .{
            .target = "PUT repos/o/r/issues/7/labels",
            .response = .{ .status = 200, .body = "[]" },
        },
        .{ .target = "PATCH repos/o/r/issues/7", .response = .{
            .status = 201,
            .body = "{\"number\": 7, \"id\": 70}",
        } },
        .{ .target = "DELETE repos/o/r/issues/7", .response = .{ .status = 204, .body = "" } },
        .{
            .target = "DELETE repos/o/r/issues/comments/9",
            .response = .{ .status = 204, .body = "" },
        },
    } };
    var src = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    _ = try src.editIssue(arena, 7, .{ .title = "New", .labels = &.{"bug"}, .state = .closed });
    try testing.expectEqualStrings("{\"labels\":[4]}", t.bodies.items[0]);
    const patch = t.bodies.items[1];
    try testing.expect(std.mem.find(u8, patch, "state_reason") == null);
    try testing.expect(std.mem.find(u8, patch, "\"title\":\"New\"") != null);
    try testing.expect(try src.deleteIssue(arena, 7));
    try src.deleteComment(arena, 7, 9);
}

test "timelines: the kinds a mirror uses, with actor and time" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/o/r/issues/3/timeline?per_page=100", .response = .{
            .status = 200,
            .body = "[{\"event\": \"labeled\", \"actor\": {\"login\": \"ada\"}, " ++
                "\"created_at\": \"2024-01-01T00:00:00Z\"}, {\"event\": \"commented\", " ++
                "\"actor\": {\"login\": \"bob\"}, \"created_at\": \"2024-01-02T00:00:00Z\"}, " ++
                "{\"event\": \"renamed\", \"actor\": {\"login\": \"bob\"}, " ++
                "\"created_at\": \"2024-01-03T00:00:00Z\"}]",
        } },
        .{ .target = "repos/o/r/issues/3/timeline?limit=50", .response = .{
            .status = 200,
            .body = "[{\"type\": \"close\", \"user\": {\"login\": \"ada\"}, " ++
                "\"created_at\": \"2024-01-01T01:00:00+01:00\"}]",
        } },
    } };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    const e = try gh.timeline(arena, 3);
    try testing.expectEqual(@as(usize, 2), e.len);
    try testing.expectEqual(contract.Event.Kind.labels, e[0].kind);
    try testing.expectEqualStrings("bob", e[1].actor.login);
    var fj = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    const f = try fj.timeline(arena, 3);
    try testing.expectEqual(contract.Event.Kind.state, f[0].kind);
    try testing.expectEqual(@as(i64, 1_704_067_200), f[0].time.seconds);
}

test "relations: GitHub sub-issues and blockers by ID, Forgejo dependencies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/o/r/issues/5/dependencies/blocked_by?per_page=100", .response = .{
            .status = 200,
            .body =
            \\[{"number":3,"id":30,"repository_url":"https://api.github.com/repos/o/r"}]
            ,
            .next = "repos/o/r/issues/5/dependencies/blocked_by?page=2",
        } },
        .{ .target = "repos/o/r/issues/5/dependencies/blocked_by?page=2", .response = .{
            .status = 200,
            .body =
            \\[{"number":4,"repository_url":"https://api.github.com/repos/o/r"},
            \\ {"number":3,"repository_url":"https://api.github.com/repos/o/unrelated"}]
            ,
        } },
        .{ .target = "repos/o/r/issues/5/sub_issues?per_page=100", .response = .{
            .status = 200,
            .body =
            \\[{"number":8,"id":80,"repository_url":"https://api.github.com/repos/o/r"},
            \\ {"number":9,"id":90,"repository_url":"https://api.github.com/repos/o/r"}]
            ,
        } },
        .{
            .target = "POST repos/o/r/issues/5/sub_issues",
            .response = .{ .status = 201, .body = "{}" },
        },
        .{
            .target = "DELETE repos/o/r/issues/5/dependencies/blocked_by/30",
            .response = .{ .status = 200, .body = "{}" },
        },
    } };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    try testing.expectEqualSlices(u64, &.{ 3, 4 }, try gh.blockedBy(arena, 5));
    try testing.expectEqualSlices(u64, &.{ 8, 9 }, (try gh.children(arena, 5)).?);
    try gh.link(arena, .{ .kind = .child, .number = 5, .other = 8, .other_id = 80 }, true);
    try testing.expectEqualStrings(
        "{\"sub_issue_id\":80,\"replace_parent\":true}",
        t.bodies.items[0],
    );
    try gh.link(arena, .{ .kind = .blocked_by, .number = 5, .other = 3, .other_id = 30 }, false);

    var u: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/o/r/issues/5/dependencies?limit=50", .response = .{
            .status = 200,
            .body = "[{\"number\":3,\"id\":30,\"repository\":{\"full_name\":\"o/r\"}}]",
        } },
        .{
            .target = "POST repos/o/r/issues/5/dependencies",
            .response = .{ .status = 201, .body = "{}" },
        },
    } };
    var fj = Rest(FixtureTransport).init(&u, try contract.Repository.parse("forgejo:o/r"));
    try testing.expectEqualSlices(u64, &.{3}, try fj.blockedBy(arena, 5));
    try testing.expect((try fj.children(arena, 5)) == null);
    // A parent depends on its child.
    try fj.link(arena, .{ .kind = .child, .number = 5, .other = 8 }, true);
    try testing.expectEqualStrings(
        "{\"owner\":\"o\",\"repo\":\"r\",\"index\":8}",
        u.bodies.items[0],
    );
}

test "milestones: listed, made and edited, dates as days" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/o/r/milestones?state=all&per_page=100", .response = .{
            .status = 200,
            .body = "[{\"number\": 3, \"title\": \"v1\", \"description\": \"d\"," ++
                " \"due_on\": \"2026-12-01T08:00:00Z\", \"state\": \"closed\"," ++
                " \"updated_at\": \"2026-11-01T10:00:00Z\"}]",
        } },
        .{ .target = "POST repos/o/r/milestones", .response = .{
            .status = 201,
            .body = "{\"number\": 4, \"title\": \"v2\", \"state\": \"open\"}",
        } },
        .{
            .target = "PATCH repos/o/r/milestones/3",
            .response = .{ .status = 200, .body = "{}" },
        },
    } };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    const ms = try gh.milestones(arena);
    try testing.expectEqual(@as(u64, 3), ms[0].id);
    try testing.expectEqualStrings("2026-12-01", ms[0].due.?);
    try testing.expectEqual(contract.State.closed, ms[0].state);
    try testing.expect(ms[0].updated > 0);
    const made = try gh.createMilestone(arena, .{ .title = "v2", .due = "2027-01-02" });
    try testing.expectEqual(@as(u64, 4), made.id);
    try testing.expectEqualStrings(
        "{\"title\":\"v2\",\"due_on\":\"2027-01-02T12:00:00Z\"}",
        t.bodies.items[0],
    );
    try gh.editMilestone(arena, 3, .{ .due = "", .state = .open });
    try testing.expectEqualStrings("{\"due_on\":null,\"state\":\"open\"}", t.bodies.items[1]);
}

test "editors: GitHub's GraphQL, none on Gitea" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{.{
        .target = "POST graphql",
        .response = .{
            .status = 200,
            .body = "{\"data\": {\"repository\": {\"issue\": {\"editor\": {\"login\": \"bob\"}," ++
                " \"comments\": {\"nodes\": [{\"databaseId\": 7, \"editor\": null}," ++
                " {\"databaseId\": 8, \"editor\": {\"login\": \"eve\"}}]}}}}}",
        },
    }} };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    const eds = (try gh.editors(arena, 5)).?;
    try testing.expectEqual(@as(usize, 2), eds.len);
    try testing.expectEqualStrings("bob", eds[0].user.login);
    try testing.expectEqual(@as(?u64, 8), eds[1].comment);
    try testing.expect(std.mem.find(u8, t.bodies.items[0], "\"n\":5") != null);
    var fj = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    try testing.expect((try fj.editors(arena, 5)) == null);
}

test "locks and hidden comments: GitHub's reasons, Forgejo's own, minimized by GraphQL" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "PUT repos/o/r/issues/5/lock", .response = .{ .status = 204, .body = "" } },
        .{
            .target = "DELETE repos/o/r/issues/5/lock",
            .response = .{ .status = 204, .body = "" },
        },
        .{ .target = "POST graphql", .response = .{
            .status = 200,
            .body = "{\"data\": {\"repository\": {\"issues\": {" ++
                "\"pageInfo\": {\"hasNextPage\": false, \"endCursor\": null}," ++
                " \"nodes\": [{\"number\": 5, \"comments\": {\"nodes\": [" ++
                "{\"databaseId\": 7, \"isMinimized\": false, \"minimizedReason\": null}," ++
                " {\"databaseId\": 8, \"isMinimized\": true," ++
                " \"minimizedReason\": \"spam\"}]}}]}}}}",
        } },
    } };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    // A reason of GitHub's goes; another doesn't.
    try gh.lock(arena, 5, true, "Too Heated");
    const heated = "\"lock_reason\":\"too heated\"";
    try testing.expect(std.mem.find(u8, t.bodies.items[0], heated) != null);
    try gh.lock(arena, 5, true, "because");
    try testing.expect(std.mem.find(u8, t.bodies.items[1], "lock_reason") == null);
    try gh.lock(arena, 5, false, null);
    const hid = try gh.hidden(arena);
    try testing.expectEqual(@as(usize, 1), hid.len);
    try testing.expectEqual(@as(u64, 8), hid[0].comment);
    try testing.expectEqualStrings("spam", hid[0].reason.?);
    var fj = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    try fj.lock(arena, 5, true, "spam");
    const last = t.bodies.items[t.bodies.items.len - 1];
    try testing.expect(std.mem.find(u8, last, "\"reason\":\"spam\"") != null);
    try testing.expectEqual(@as(usize, 0), (try fj.hidden(arena)).len);
}

test "lock: Forgejo's 409 is done; hidden comments take no write" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "PUT repos/o/r/issues/5/lock", .response = .{ .status = 409, .body = "" } },
        .{ .target = "DELETE repos/o/r/issues/6/lock", .response = .{ .status = 409, .body = "" } },
        .{ .target = "PUT repos/o/r/issues/7/lock", .response = .{ .status = 500, .body = "" } },
        .{ .target = "POST graphql", .response = .{
            .status = 200,
            .body = "{\"data\": {\"repository\": {\"issues\": {" ++
                "\"pageInfo\": {\"hasNextPage\": false, \"endCursor\": null}," ++
                " \"nodes\": []}}}}",
        } },
    } };
    var fj = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    try fj.lock(arena, 5, true, null);
    try fj.lock(arena, 6, false, null);
    try testing.expectError(error.BadResponse, fj.lock(arena, 7, true, null));
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    var budget: contract.WriteBudget = .{ .limit = 0 };
    gh.setWriteBudget(&budget);
    try testing.expectEqual(@as(usize, 0), (try gh.hidden(arena)).len);
}

test "labels: GitHub's names ignore case, so `Bug` is its `bug`; Gitea's don't" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{
        .{ .target = "repos/o/r/labels?per_page=100", .response = .{
            .status = 200,
            .body = "[{\"name\": \"bug\", \"id\": 5}]",
        } },
        .{ .target = "PATCH repos/o/r/issues/9", .response = .{
            .status = 200,
            .body = "{\"number\": 9, \"id\": 90, \"title\": \"x\"}",
        } },
    } };
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    _ = try gh.editIssue(arena, 9, .{ .labels = &.{"Bug"} });
    for (t.requests.items) |r| try testing.expect(!std.mem.startsWith(u8, r, "POST"));
    try testing.expectEqual(@as(?u64, null), blk: {
        var fj = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
        fj.labels = .empty;
        try fj.labels.?.put(arena, "bug", 5);
        break :blk fj.labelId("Bug");
    });
}

test "images: Gitea's issue assets, none on GitHub" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: FixtureTransport = .{ .answers = &.{.{
        .target = "POST repos/o/r/issues/5/assets",
        .response = .{
            .status = 201,
            .body = "{\"browser_download_url\": \"https://codeberg.org/attachments/1f\"}",
        },
    }} };
    var fj = Rest(FixtureTransport).init(&t, try contract.Repository.parse("forgejo:o/r"));
    const image: contract.Image = .{ .name = "a.png", .media_type = "image/png", .data = "PNG" };
    const url = (try fj.uploadImage(arena, 5, image)).?;
    try testing.expectEqualStrings("https://codeberg.org/attachments/1f", url);
    const body = t.bodies.items[0];
    try testing.expect(std.mem.find(u8, body, "filename=\"a.png\"") != null);
    try testing.expect(std.mem.find(u8, body, "\r\n\r\nPNG\r\n--") != null);
    var gh = Rest(FixtureTransport).init(&t, try contract.Repository.parse("github:o/r"));
    try testing.expect((try gh.uploadImage(arena, 5, image)) == null);
}
