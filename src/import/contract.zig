//! The source contract: what an import reads from a tracker. `Importer`
//! is generic over the source type, and `assertSource` checks at compile
//! time that it declares:
//!
//! ```
//! pub const Error: type;                         // SourceError, maybe more
//! fn repository(self) Repository                 // forge, host, owner, name
//! fn check(self, arena) Error!void               // reachable, signed in, repo readable
//! fn issues(self, arena, Query) Error!IssuePage  // one page, issues and PRs; `next` the cursor
//! fn issue(self, arena, number) Error!Issue      // one, in full (GitHub: closed_by)
//! fn comments(self, arena, number) Error![]const Comment  // every one, oldest first
//! fn user(self, arena, login) Error!?User        // null when gone
//! fn problem(self) []const u8                    // what the last error was about
//! ```
//!
//! Sources never prompt: a missing tool or login is an error whose
//! `problem` says what to run. The types here know nothing of any forge's
//! JSON; `github.zig` and `gitea.zig` decode it, over a transport:
//!
//! ```
//! pub const Error: type;
//! fn get(self, arena, target) Error!Response     // a path under the API root, or a URL
//! fn send(self, arena, Method, target, json) Error!Response  // forges only: a write
//! fn problem(self) []const u8
//! ```
//!
//! A host that picks the source at run time wraps the sources it has in a
//! tagged union whose methods switch on it: the union satisfies the
//! contract itself.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What every source's `Error` has, so clients handle any source alike.
pub const SourceError = error{
    /// The forge's CLI isn't installed (or not where configured).
    ToolMissing,
    /// No login for the host, or it was refused (401).
    NotSignedIn,
    /// The repository, issue or endpoint doesn't exist, or isn't visible.
    NotFound,
    /// Visible, but this login may not read it (403).
    Forbidden,
    /// The API's rate limit; `problem` says when it resets if it knows.
    RateLimited,
    /// No answer: DNS, TLS, a timeout, the tool crashing.
    Network,
    /// An answer that doesn't parse as what the API documents.
    BadResponse,
    /// The caller's cancel flag was set.
    Canceled,
    /// A write the forge refused as invalid (422): an unknown assignee, a
    /// label it won't take. `problem` has its words.
    Rejected,
    WriteBudget,
    OutOfMemory,
};

/// One of `SourceError`'s, but out of memory: the forge's or the transport's.
pub fn isSourceError(e: anyerror) bool {
    inline for (@typeInfo(SourceError).error_set.error_names.?) |name| {
        if (e == @field(anyerror, name) and e != error.OutOfMemory) return true;
    }
    return false;
}

/// Shared by the phases that write to one destination.
pub const WriteBudget = struct {
    limit: u32,
    used: u32 = 0,

    pub fn take(b: *WriteBudget) error{WriteBudget}!void {
        if (b.used >= b.limit) return error.WriteBudget;
        b.used += 1;
    }

    /// REST-backed forges count actual requests, including nested label writes.
    /// A forge without that hook counts one per write operation instead.
    pub fn before(comptime F: type, b: *WriteBudget) error{WriteBudget}!void {
        if (!countsRequests(F)) try b.take();
    }

    pub fn countsRequests(comptime F: type) bool {
        if (@hasDecl(F, "counts_requests")) return F.counts_requests;
        return @hasDecl(F, "setWriteBudget");
    }
};

pub const Forge = enum {
    github,
    gitea,
    forgejo,

    /// The prefix of `Provider-ID`, as upstream writes it.
    pub fn prefix(f: Forge) []const u8 {
        return @tagName(f);
    }

    pub fn displayName(f: Forge) []const u8 {
        return switch (f) {
            .github => "GitHub",
            .gitea => "Gitea",
            .forgejo => "Forgejo",
        };
    }

    /// Upstream's defaults when no instance is given.
    /// The forge of its own public instance's host; null for any other.
    pub fn ofHost(host: []const u8) ?Forge {
        for ([_]Forge{ .github, .forgejo, .gitea }) |f| {
            if (std.ascii.eqlIgnoreCase(host, f.defaultHost())) return f;
        }
        return null;
    }

    pub fn defaultHost(f: Forge) []const u8 {
        return switch (f) {
            .github => "github.com",
            .gitea => "gitea.com",
            .forgejo => "codeberg.org",
        };
    }

    pub fn parse(text: []const u8) ?Forge {
        return std.meta.stringToEnum(Forge, text);
    }
};

/// A repository in a tracker.
pub const Repository = struct {
    forge: Forge,
    /// `github.com`, `codeberg.org`, `git.example.com:3000/sub`: the
    /// instance, without scheme. Only default instances use upstream's
    /// hostless `Provider-ID`.
    host: []const u8,
    owner: []const u8,
    name: []const u8,
    /// Named the way upstream names it (`import`, `export`, provider
    /// `sync`, with `--url` for an instance): IDs without the instance,
    /// as upstream writes them, are its own on any instance.
    upstream_ids: bool = false,
    /// Off the default instance, writes its IDs without the instance too,
    /// so upstream finds them (`export`, provider `sync`). Others carry
    /// the instance there, so they can't be taken for the default
    /// instance's (an import, a mirror's).
    hostless_ids: bool = false,

    pub const ParseError = error{InvalidProvider};

    /// `github:owner/repo`, `forgejo:owner/repo`, `gitea:owner/repo`, on
    /// the forge's default host.
    pub fn parse(text: []const u8) ParseError!Repository {
        const colon = std.mem.findScalar(u8, text, ':') orelse return error.InvalidProvider;
        const forge = Forge.parse(text[0..colon]) orelse return error.InvalidProvider;
        const path = text[colon + 1 ..];
        const slash = std.mem.findScalar(u8, path, '/') orelse return error.InvalidProvider;
        const r: Repository = .{
            .forge = forge,
            .host = forge.defaultHost(),
            .owner = path[0..slash],
            .name = path[slash + 1 ..],
        };
        if (!validPart(r.owner) or !validPart(r.name)) return error.InvalidProvider;
        return r;
    }

    /// A mirror's `url`: `github:owner/repo`, or with the instance before
    /// them, `forgejo:git.example.com/owner/repo` (a port and a path may
    /// follow the host: `forgejo:git.example.com:3000/sub/owner/repo`).
    /// The last two segments are the owner and the repository.
    pub fn parseUrl(text: []const u8) ParseError!Repository {
        const colon = std.mem.findScalar(u8, text, ':') orelse return error.InvalidProvider;
        const forge = Forge.parse(text[0..colon]) orelse return error.InvalidProvider;
        const path = std.mem.trimEnd(u8, text[colon + 1 ..], "/");
        const last = std.mem.findScalarLast(u8, path, '/') orelse return error.InvalidProvider;
        const owner_at = if (std.mem.findScalarLast(u8, path[0..last], '/')) |i| i + 1 else 0;
        const host = if (owner_at == 0) forge.defaultHost() else path[0 .. owner_at - 1];
        if (!validHost(host)) return error.InvalidProvider;
        const r: Repository = .{
            .forge = forge,
            .host = host,
            .owner = path[owner_at..last],
            .name = path[last + 1 ..],
        };
        if (!validPart(r.owner) or !validPart(r.name)) return error.InvalidProvider;
        return r;
    }

    /// `forge:host/owner/repo`, the host always and in lower case: one
    /// text for every spelling of a `url` (what a clone trusts).
    pub fn canonical(r: Repository, arena: Allocator) Allocator.Error![]const u8 {
        const out = try std.fmt.allocPrint(arena, "{s}:{s}/{s}/{s}", .{
            r.forge.prefix(), r.host, r.owner, r.name,
        });
        const at = r.forge.prefix().len + 1;
        _ = std.ascii.lowerString(out[at..][0..r.host.len], out[at..][0..r.host.len]);
        return out;
    }

    /// A host, with a port and a path: no scheme, spaces, user or query.
    fn validHost(s: []const u8) bool {
        if (s.len == 0 or s.len > 255 or s[0] == '/' or s[0] == ':') return false;
        for (s) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', ':', '/' => {},
            else => return false,
        };
        return std.mem.find(u8, s, "//") == null;
    }

    /// Owners and repository names as the forges allow them: letters,
    /// digits, `-`, `_` and `.`, not `.` or `..`.
    pub fn validPart(s: []const u8) bool {
        if (s.len == 0 or s.len > 100) return false;
        if (std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
        for (s) |c| switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
            else => return false,
        };
        return true;
    }

    /// `github:owner/repo`.
    pub fn format(r: Repository, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}:{s}/{s}", .{ r.forge.prefix(), r.owner, r.name });
    }

    /// As `parseUrl` takes it: the host before the owner when it isn't
    /// the forge's default. `std.fmt.alt(r, .formatAddress)`.
    pub fn formatAddress(r: Repository, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.ascii.eqlIgnoreCase(r.host, r.forge.defaultHost())) return r.format(w);
        try w.print("{s}:{s}/{s}/{s}", .{ r.forge.prefix(), r.host, r.owner, r.name });
    }

    pub fn eql(a: Repository, b: Repository) bool {
        return a.forge == b.forge and std.ascii.eqlIgnoreCase(a.host, b.host) and
            std.ascii.eqlIgnoreCase(a.owner, b.owner) and std.ascii.eqlIgnoreCase(a.name, b.name);
    }

    fn providerPrefix(r: Repository, arena: Allocator) Allocator.Error![]const u8 {
        return if (r.hostless_ids or std.ascii.eqlIgnoreCase(r.host, r.forge.defaultHost()))
            std.fmt.allocPrint(arena, "{f}", .{r})
        else
            r.canonical(arena);
    }

    /// `Provider-ID` of issue `number`: `github:owner/repo#12`.
    pub fn providerId(r: Repository, arena: Allocator, number: u64) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}#{d}", .{ try r.providerPrefix(arena), number });
    }

    /// `Provider-Comment-ID` of a comment: `github:owner/repo#comment-123`.
    pub fn commentId(r: Repository, arena: Allocator, id: u64) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(arena, "{s}#comment-{d}", .{ try r.providerPrefix(arena), id });
    }

    pub fn fromProviderId(id: []const u8) ?Repository {
        const hash = std.mem.findScalar(u8, id, '#') orelse return null;
        return parseUrl(id[0..hash]) catch null;
    }

    /// What follows the `#` of a `Provider-ID` of this repository. One
    /// with a host matches by host and path, as `eql`. One without
    /// (upstream's) names the forge's default instance, or with
    /// `upstream_ids` this one: GitHub's owner and name ignoring case, as
    /// github.com does; Gitea's and Forgejo's exactly as written, as upstream
    /// compares them, since upstream writes them for any instance. So
    /// `forgejo:acme/app` isn't Codeberg's `Acme/app`, nor a mirror's
    /// `acme/app` on another instance (a receipt for one destination never
    /// counts for another).
    fn providerSuffix(r: Repository, id: []const u8) ?[]const u8 {
        const hash = std.mem.findScalar(u8, id, '#') orelse return null;
        const source = parseUrl(id[0..hash]) catch return null;
        const matches = if (hostless(id[0..hash])) blk: {
            if (source.forge != r.forge) break :blk false;
            if (!r.upstream_ids and !std.ascii.eqlIgnoreCase(r.host, source.host)) break :blk false;
            break :blk if (r.forge == .github)
                std.ascii.eqlIgnoreCase(source.owner, r.owner) and
                    std.ascii.eqlIgnoreCase(source.name, r.name)
            else
                std.mem.eql(u8, source.owner, r.owner) and std.mem.eql(u8, source.name, r.name);
        } else r.eql(source);
        if (!matches) return null;
        return id[hash + 1 ..];
    }

    /// `forgejo:owner/repo`: no instance named.
    fn hostless(prefix: []const u8) bool {
        const colon = std.mem.findScalar(u8, prefix, ':') orelse return false;
        return std.mem.count(u8, prefix[colon + 1 ..], "/") == 1;
    }

    /// What people call the site: "Codeberg" for codeberg.org, else the
    /// forge's name ("GitHub", "Gitea", "Forgejo").
    pub fn siteName(r: Repository) []const u8 {
        const end = std.mem.findAny(u8, r.host, ":/") orelse r.host.len;
        if (std.ascii.eqlIgnoreCase(r.host[0..end], "codeberg.org")) return "Codeberg";
        return r.forge.displayName();
    }

    /// Null for another repository's number, or for a comment.
    pub fn numberOf(r: Repository, provider_id: []const u8) ?u64 {
        const number = r.providerSuffix(provider_id) orelse return null;
        return std.fmt.parseInt(u64, number, 10) catch null;
    }

    pub fn commentNumber(r: Repository, id: []const u8) ?u64 {
        const suffix = r.providerSuffix(id) orelse return null;
        if (!std.mem.startsWith(u8, suffix, "comment-")) return null;
        return std.fmt.parseInt(u64, suffix["comment-".len..], 10) catch null;
    }
};

/// A point in time as the forges give it (RFC 3339).
pub const Time = struct {
    seconds: i64,
    /// Minutes east of UTC.
    offset_minutes: i16 = 0,

    pub const ParseError = error{InvalidTime};

    /// `2024-05-01T12:30:00Z`, `2024-05-01T14:30:00+02:00`, with optional
    /// fractional seconds.
    pub fn parse(s: []const u8) ParseError!Time {
        if (s.len < 20 or s[4] != '-' or s[7] != '-' or (s[10] != 'T' and s[10] != 't') or
            s[13] != ':' or s[16] != ':') return error.InvalidTime;
        const year = try digits(s[0..4]);
        const month = try digits(s[5..7]);
        const day = try digits(s[8..10]);
        const hour = try digits(s[11..13]);
        const minute = try digits(s[14..16]);
        const second = try digits(s[17..19]);
        if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or
            second > 60) return error.InvalidTime;
        var i: usize = 19;
        if (s[i] == '.') {
            i += 1;
            const start = i;
            while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
            if (i == start) return error.InvalidTime;
        }
        if (i >= s.len) return error.InvalidTime;
        var offset: i32 = 0;
        switch (s[i]) {
            'Z', 'z' => {
                if (i + 1 != s.len) return error.InvalidTime;
            },
            '+', '-' => {
                if (s.len != i + 6 or s[i + 3] != ':') return error.InvalidTime;
                const oh = try digits(s[i + 1 .. i + 3]);
                const om = try digits(s[i + 4 .. i + 6]);
                if (oh > 23 or om > 59) return error.InvalidTime;
                offset = @intCast(oh * 60 + om);
                if (s[i] == '-') offset = -offset;
            },
            else => return error.InvalidTime,
        }
        const days = daysFromCivil(year, @intCast(month), @intCast(day));
        const local = days * 86400 + hour * 3600 + minute * 60 + @min(second, 59);
        return .{ .seconds = local - @as(i64, offset) * 60, .offset_minutes = @intCast(offset) };
    }

    fn digits(s: []const u8) ParseError!i64 {
        var v: i64 = 0;
        for (s) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidTime;
            v = v * 10 + (c - '0');
        }
        return v;
    }

    /// Days since 1970-01-01 (Howard Hinnant's algorithm).
    fn daysFromCivil(y_in: i64, m: u32, d: u32) i64 {
        const y = if (m <= 2) y_in - 1 else y_in;
        const era = @divFloor(y, 400);
        const yoe = y - era * 400;
        const mp: i64 = if (m > 2) m - 3 else m + 9;
        const doy = @divFloor(153 * mp + 2, 5) + d - 1;
        const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
        return era * 146097 + doe - 719468;
    }
};

pub const State = enum { open, closed };

/// Which issues a query lists.
pub const StateFilter = enum {
    open,
    closed,
    all,

    pub fn parse(text: []const u8) ?StateFilter {
        return std.meta.stringToEnum(StateFilter, text);
    }
};

/// Why a closed issue was closed, where the forge says (GitHub).
pub const StateReason = enum {
    completed,
    not_planned,
    duplicate,

    /// This format's `Reason` values for it.
    pub fn reason(r: StateReason) []const u8 {
        return switch (r) {
            .completed => "completed",
            .not_planned => "wontfix",
            .duplicate => "duplicate",
        };
    }
};

pub const Issue = struct {
    number: u64,
    title: []const u8,
    body: []const u8 = "",
    state: State = .open,
    state_reason: ?StateReason = null,
    /// As the issue gives them: GitHub's have no name or email, which
    /// `user` looks up.
    author: User,
    closed_by: ?User = null,
    created: Time,
    updated: ?Time = null,
    closed: ?Time = null,
    labels: []const []const u8 = &.{},
    assignees: []const User = &.{},
    milestone: ?[]const u8 = null,
    /// Listed with the issues by the forge; imports skip them.
    pull_request: bool = false,
    /// How many comments the forge counts; null when it doesn't say.
    comments: ?u32 = null,
    /// Reactions the forge counts, where it says (GitHub); null: unknown.
    reactions: ?u32 = null,
    /// Its blockers and sub-issues the forge counts, where it says
    /// (GitHub); null: unknown.
    relations: ?u32 = null,
    /// `owner/name` of the repository it is in now: another one when it
    /// was transferred. Null when the forge doesn't say.
    repo_path: ?[]const u8 = null,
    /// The forge's own ID of the issue.
    id: ?u64 = null,
    /// Its conversation locked: only people with write access comment.
    /// Null when the forge doesn't say.
    locked: ?bool = null,
    /// Why, where the forge says (GitHub: `off-topic`, `too heated`,
    /// `resolved`, `spam`).
    lock_reason: ?[]const u8 = null,
};

/// A comment a moderator hid on a forge (GitHub's "minimized": spam,
/// abuse, off-topic, outdated...): still there, folded away.
pub const Hidden = struct {
    /// The issue's number there.
    number: u64,
    /// The comment's ID there.
    comment: u64,
    reason: ?[]const u8 = null,
};

pub const Comment = struct {
    id: u64,
    author: User,
    body: []const u8,
    created: Time,
    updated: ?Time = null,
    /// As `Issue.reactions`.
    reactions: ?u32 = null,
};

/// A relation between two issues there, by number and the forge's own
/// ID (GitHub's sub-issue and dependency APIs take the ID).
pub const Link = struct {
    kind: enum { blocked_by, child },
    /// The blocked issue, or the parent.
    number: u64,
    /// The blocker, or the child.
    other: u64,
    other_id: ?u64 = null,
};

/// A read a run is about to make, for a forge that can make many at once
/// (`prefetch`): the first page of each, as its method asks for it.
pub const Read = union(enum) {
    comments: u64,
    timeline: u64,
    /// An issue's, or with `comment` one of its comments'.
    reactions: struct { number: u64, comment: ?u64 = null },
    blocked_by: u64,
    children: u64,
    /// A run's first reads: the repository, the account, the milestones,
    /// and the first page of issues (all of them, or updated since).
    repo,
    user,
    milestones,
    issues: ?i64,
    /// The repository's git refs under `refs/<ns>/` (`Rest.refs`).
    refs: []const u8,
};

/// A git ref as the forge's API lists it.
pub const GitRef = struct { name: []const u8, sha: []const u8 };

/// A reaction: `+1`, `-1`, `laugh`, `confused`, `heart`, `hooray`,
/// `rocket`, `eyes` (both forges' names).
pub const Reaction = struct { content: []const u8, user: User, id: ?u64 = null };

/// What a timeline says about a change of an issue: who and when.
pub const Event = struct {
    kind: Kind,
    actor: User,
    time: Time,
    /// A close by a commit (`Fixes #12` pushed there): the commit's ID.
    commit: ?[]const u8 = null,

    pub const Kind = enum { title, body, state, labels, assignees, milestone, other };
};

pub const User = struct {
    login: []const u8,
    id: ?u64 = null,
    /// Null when the profile has none or hides it.
    name: ?[]const u8 = null,
    email: ?[]const u8 = null,

    /// Within one forge. Prefer stable account IDs to mutable login names.
    pub fn sameAccount(a: User, b: User) bool {
        if (a.id) |x| if (b.id) |y| return x == y;
        return a.login.len != 0 and std.ascii.eqlIgnoreCase(a.login, b.login);
    }
};

pub const Query = struct {
    state: StateFilter = .open,
    /// Null for the first page, else the `next` of the page before.
    cursor: ?[]const u8 = null,
    /// Only issues updated at or after this time (Unix seconds); null:
    /// all. A source may list more, never fewer.
    since: ?i64 = null,
};

pub const IssuePage = struct {
    /// Pull requests included, marked.
    issues: []const Issue,
    /// The cursor of the next page (the source's own: a URL for the REST
    /// sources), null on the last.
    next: ?[]const u8,
};

/// One answer of a REST API.
pub const Response = struct {
    status: u16,
    body: []const u8,
    /// The `Link` header's `rel="next"` URL.
    next: ?[]const u8 = null,
    /// `X-Total-Count`, where the API sends it.
    total: ?u64 = null,
    /// When a rate limit resets (`X-RateLimit-Reset`), seconds since 1970.
    rate_limit_reset: ?i64 = null,
    /// `X-RateLimit-Remaining`.
    rate_limit_remaining: ?u64 = null,
    /// `Retry-After`, seconds: GitHub's secondary limits, a 503.
    retry_after: ?u64 = null,
    /// `X-OAuth-Scopes`: what a GitHub classic token may do, comma-separated.
    scopes: ?[]const u8 = null,
};

pub fn assertSource(comptime S: type) void {
    comptime {
        if (!@hasDecl(S, "Error") or @TypeOf(S.Error) != type)
            @compileError(@typeName(S) ++ " must declare `pub const Error = error{...};`");
        for (@typeInfo(SourceError).error_set.error_names.?) |name| {
            if (!errorSetHas(S.Error, name))
                @compileError(@typeName(S) ++ ".Error is missing SourceError." ++ name);
        }
        const required = [_][]const u8{
            "repository", "check", "issues", "issue", "comments", "user", "problem",
        };
        for (required) |name| {
            if (!@hasDecl(S, name))
                @compileError(@typeName(S) ++ " is missing source operation `" ++ name ++ "`");
        }
    }
}

// The forge contract: a source a mirror can also write to. `assertForge`
// checks, beyond `assertSource`:
//
// ```
// fn me(self, arena) Error!User                      // the account writing
// fn createIssue(self, arena, NewIssue) Error!Made
// fn editIssue(self, arena, number, IssuePatch) Error!Made
// fn deleteIssue(self, arena, number) Error!bool     // false: the API can't
// fn createComment(self, arena, number, body) Error!MadeComment
// fn editComment(self, arena, number, id, body) Error!MadeComment
// fn deleteComment(self, arena, number, id) Error!void
// fn createdBy(self, arena, login, since: Time) Error![]const Issue  // for crash repair
// fn timeline(self, arena, number) Error![]const Event  // who changed what, oldest first
// fn isPrivate(self, arena) Error!bool                  // not public (private or internal)
// fn canPush(self, arena) Error!?bool                   // the account may push; null: unknown
// fn commitMessage(self, arena, sha) Error!?[]const u8  // of a commit there
// fn originalUrl(self, arena) Error!?[]const u8         // what it was migrated from
// fn reactions(self, arena, number, comment: ?u64) Error![]const Reaction
// fn react(self, arena, number, comment: ?u64, content) Error!void    // as the account
// fn unreact(self, arena, number, comment: ?u64, content) Error!void  // the account's own
// fn blockedBy(self, arena, number) Error![]const u64      // numbers there
// fn link(self, arena, Link, add: bool) Error!void
// fn children(self, arena, number) Error!?[]const u64      // null: no sub-issues there
// fn milestones(self, arena) Error![]const Milestone
// fn createMilestone(self, arena, MilestonePatch) Error!Milestone  // every field given
// fn editMilestone(self, arena, id, MilestonePatch) Error!void
// fn uploadImage(self, arena, number, Image) Error!?[]const u8  // its URL; null: can't
// fn download(self, arena, url, max_bytes) Error![]const u8   // an image it hosts
// fn editors(self, arena, number) Error!?[]const Editor      // null: it doesn't say
// ```
//
// Labels, milestones and assignees go by name and login: each forge
// resolves them to its own IDs, creating missing labels and milestones.

pub const Method = enum { POST, PATCH, PUT, DELETE };

/// What a forge made or changed.
pub const Made = struct {
    number: u64,
    /// The forge's own ID of the issue (GitHub's sub-issue API needs it).
    id: ?u64 = null,
    updated: ?Time = null,
    /// Who wrote it, as the forge says: the token's account, also for a
    /// token that can't read it itself.
    author: ?User = null,
    /// A complete issue representation, when included in the answer.
    observed: ?Issue = null,
};

pub const MadeComment = struct {
    id: u64,
    updated: ?Time = null,
    author: ?User = null,
    body: ?[]const u8 = null,
};

/// A milestone there: GitHub's number or Gitea's ID is `id`.
pub const Milestone = struct {
    id: u64,
    title: []const u8,
    description: []const u8 = "",
    /// `YYYY-MM-DD`.
    due: ?[]const u8 = null,
    state: State = .open,
    updated: i64 = 0,
};

/// Who last edited an issue's body (`comment` null) or a comment.
pub const Editor = struct { comment: ?u64 = null, user: User };

pub const Image = struct {
    name: []const u8,
    media_type: []const u8,
    data: []const u8,
};

/// Null leaves a field; `due` "" clears it.
pub const MilestonePatch = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    due: ?[]const u8 = null,
    state: ?State = null,
};

pub const NewIssue = struct {
    title: []const u8,
    body: []const u8 = "",
    labels: []const []const u8 = &.{},
    /// Logins on that forge.
    assignees: []const []const u8 = &.{},
    milestone: ?[]const u8 = null,
};

/// A field left null stays as it is.
pub const IssuePatch = struct {
    title: ?[]const u8 = null,
    body: ?[]const u8 = null,
    state: ?State = null,
    /// With `state = .closed`.
    state_reason: ?StateReason = null,
    labels: ?[]const []const u8 = null,
    assignees: ?[]const []const u8 = null,
    /// "" takes the milestone off.
    milestone: ?[]const u8 = null,

    pub fn isEmpty(p: IssuePatch) bool {
        return p.title == null and p.body == null and p.state == null and p.labels == null and
            p.assignees == null and p.milestone == null;
    }
};

pub fn assertForge(comptime F: type) void {
    assertSource(F);
    comptime {
        const required = [_][]const u8{
            "me",            "createIssue", "editIssue",     "deleteIssue",
            "createComment", "editComment", "deleteComment", "createdBy",
            "timeline",      "isPrivate",   "commitMessage", "originalUrl",
            "reactions",     "react",       "unreact",       "blockedBy",
            "link",          "children",    "milestones",    "createMilestone",
            "editMilestone", "uploadImage", "download",      "editors",
            "lock",          "hidden",      "canPush",
        };
        for (required) |name| {
            if (!@hasDecl(F, name))
                @compileError(@typeName(F) ++ " is missing forge operation `" ++ name ++ "`");
        }
    }
}

pub fn assertTransport(comptime T: type) void {
    comptime {
        if (!@hasDecl(T, "Error") or @TypeOf(T.Error) != type)
            @compileError(@typeName(T) ++ " must declare `pub const Error = error{...};`");
        for (@typeInfo(T.Error).error_set.error_names orelse
            @compileError(@typeName(T) ++ ".Error must be a subset of SourceError")) |name|
        {
            if (!errorSetHas(SourceError, name))
                @compileError(@typeName(T) ++ ".Error has " ++ name ++ ", not a SourceError");
        }
        for ([_][]const u8{ "get", "problem" }) |name| {
            if (!@hasDecl(T, name))
                @compileError(@typeName(T) ++ " is missing transport operation `" ++ name ++ "`");
        }
    }
}

fn errorSetHas(comptime E: type, comptime name: []const u8) bool {
    const names = @typeInfo(E).error_set.error_names orelse return true; // anyerror
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const testing = std.testing;

test "Repository: parseUrl and canonical" {
    const a = std.testing.allocator;
    const plain = try Repository.parseUrl("forgejo:acme/app");
    try std.testing.expectEqualStrings("codeberg.org", plain.host);
    const c1 = try plain.canonical(a);
    defer a.free(c1);
    try std.testing.expectEqualStrings("forgejo:codeberg.org/acme/app", c1);
    const same = try Repository.parseUrl("forgejo:Codeberg.org/acme/app/");
    const c2 = try same.canonical(a);
    defer a.free(c2);
    try std.testing.expectEqualStrings(c1, c2);
    const deep = try Repository.parseUrl("gitea:git.example.com:3000/sub/o/r");
    try std.testing.expectEqualStrings("git.example.com:3000/sub", deep.host);
    try std.testing.expectEqualStrings("o", deep.owner);
    try std.testing.expectEqualStrings("r", deep.name);
    for ([_][]const u8{
        "forgejo:https://x/o/r", "github:o", "gitlab:o/r", "forgejo:a b/o/r", "forgejo:/o/r",
    }) |bad| try std.testing.expectError(error.InvalidProvider, Repository.parseUrl(bad));
}

test "Repository: parse and IDs" {
    const r = try Repository.parse("github:octo/hello-world");
    try testing.expectEqual(Forge.github, r.forge);
    try testing.expectEqualStrings("github.com", r.host);
    try testing.expectEqualStrings("octo", r.owner);
    try testing.expectEqualStrings("hello-world", r.name);
    var buf: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const a = fba.allocator();
    try testing.expectEqualStrings("github:octo/hello-world#12", try r.providerId(a, 12));
    try testing.expectEqualStrings(
        "github:octo/hello-world#comment-9",
        try r.commentId(a, 9),
    );
    try testing.expectEqual(@as(?u64, 12), r.numberOf("github:octo/hello-world#12"));
    try testing.expectEqual(@as(?u64, null), r.numberOf("github:octo/other#12"));
    try testing.expectEqual(@as(?u64, null), r.numberOf("github:octo/hello-world#comment-9"));
    const f = try Repository.parse("forgejo:a/b.c");
    try testing.expectEqualStrings("codeberg.org", f.host);
    for ([_][]const u8{
        "github", "github:a", "gitlab:a/b", "github:a/b/c", "github:/b", "github:a/..",
    }) |bad|
        try testing.expectError(error.InvalidProvider, Repository.parse(bad));
}

test "Repository: IDs with and without an instance" {
    var buf: [512]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const a = fba.allocator();
    const codeberg = try Repository.parseUrl("forgejo:Acme/app");
    const own = try Repository.parseUrl("forgejo:git.example.com:3000/acme/app");
    // Off the default instance, the ID names it, and only that one matches.
    const id = try own.providerId(a, 7);
    try testing.expectEqualStrings("forgejo:git.example.com:3000/acme/app#7", id);
    try testing.expectEqual(@as(?u64, 7), own.numberOf(id));
    try testing.expectEqual(@as(?u64, null), codeberg.numberOf(id));
    try testing.expectEqual(@as(?u64, 7), own.numberOf("forgejo:GIT.example.com:3000/Acme/APP#7"));
    // Without one (upstream's): the default instance, owner and name as
    // written; not Codeberg's Acme/app, nor acme/app on another instance.
    try testing.expectEqual(@as(?u64, null), own.numberOf("forgejo:acme/app#40"));
    try testing.expectEqual(@as(?u64, null), codeberg.numberOf("forgejo:acme/app#40"));
    try testing.expectEqual(@as(?u64, 41), codeberg.numberOf("forgejo:Acme/app#41"));
    try testing.expectEqual(@as(?u64, 3), codeberg.commentNumber("forgejo:Acme/app#comment-3"));
    // Named as upstream names it (`--url`): upstream's IDs read, either
    // way; written with the instance unless asked for upstream's.
    var upstream = own;
    upstream.upstream_ids = true;
    try testing.expectEqualStrings(
        "forgejo:git.example.com:3000/acme/app#9",
        try upstream.providerId(a, 9),
    );
    upstream.hostless_ids = true;
    try testing.expectEqualStrings("forgejo:acme/app#9", try upstream.providerId(a, 9));
    try testing.expectEqual(@as(?u64, 40), upstream.numberOf("forgejo:acme/app#40"));
    try testing.expectEqual(@as(?u64, 7), upstream.numberOf(id));
    try testing.expectEqual(@as(?u64, null), upstream.numberOf("forgejo:Acme/app#40"));
    // GitHub's names are one ignoring case.
    const gh = try Repository.parse("github:octo/hello");
    try testing.expectEqual(@as(?u64, 5), gh.numberOf("github:Octo/Hello#5"));
    try testing.expectEqualStrings("Codeberg", codeberg.siteName());
    try testing.expectEqualStrings("Forgejo", own.siteName());
}

test "Time.parse" {
    try testing.expectEqual(Time{ .seconds = 0 }, try Time.parse("1970-01-01T00:00:00Z"));
    try testing.expectEqual(
        Time{ .seconds = 1_714_566_600 },
        try Time.parse("2024-05-01T12:30:00Z"),
    );
    try testing.expectEqual(
        Time{ .seconds = 1_714_566_600, .offset_minutes = 120 },
        try Time.parse("2024-05-01T14:30:00+02:00"),
    );
    try testing.expectEqual(
        Time{ .seconds = 1_714_566_600, .offset_minutes = -90 },
        try Time.parse("2024-05-01T11:00:00.123-01:30"),
    );
    for ([_][]const u8{
        "",                    "2024-05-01",               "2024-13-01T00:00:00Z",
        "2024-05-01T00:00:00", "2024-05-01T00:00:00+0200",
    }) |bad|
        try testing.expectError(error.InvalidTime, Time.parse(bad));
}

test assertSource {
    assertSource(@import("FakeSource.zig"));
}
