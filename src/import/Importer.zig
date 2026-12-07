//! Importing a tracker's issues into this repository, as upstream's
//! `git issue import` does, in two steps that every client shares:
//! `plan` reads the source and says what each remote issue would get,
//! `apply` writes the chosen items. Typed results, nothing printed.
//!
//! What lands (format.md §9): the root with the remote title, body,
//! labels, assignees, milestone, number (when free here) and `Provider-ID`,
//! authored by the remote author at its creation time; a commit per comment
//! with `Provider-Comment-ID`; for a closed issue a close commit at its
//! close time, restating `Provider-ID`. A re-import adds new comments and
//! follows a remote close or reopen when the local state was last set by
//! an import; it never changes title, body or labels. Every write is an
//! ordinary write, so a run that stops halfway is completed by the next.

const std = @import("std");
const mirror_text = @import("../mirror/text.zig");
const Allocator = std.mem.Allocator;
const contract = @import("contract.zig");
const repo_mod = @import("../engine/repo.zig");
const issue_model = @import("../model/issue.zig");
const labels_fmt = @import("../format/labels.zig");
const core_fmt = @import("../format/core.zig");
const fields_fmt = @import("../format/fields.zig");
const Signature = @import("../backend/object.zig").Signature;
const Oid = @import("../backend/object.zig").Oid;
const repo_config = @import("../engine/repo_config.zig");
const labels_mod = @import("../mirror/labels.zig");
const milestone_mod = @import("../engine/milestone.zig");

pub const Options = struct {
    state: contract.StateFilter = .open,
    /// Called as the work goes, on the caller's thread.
    progress: ?Progress = null,
    /// Read between requests and writes: once true, `plan` fails with
    /// Canceled and `apply` stops, keeping what it wrote.
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Progress = struct {
    context: ?*anyopaque = null,
    call: *const fn (context: ?*anyopaque, event: Event) void,

    pub const Event = union(enum) {
        /// `plan`: a page of the list read, `issues` so far.
        listed: struct { issues: usize },
        /// `plan`: comments of an imported issue read, to count new ones.
        checked: struct { done: usize, total: usize },
        /// `apply`: an item written (or failed).
        applied: struct { done: usize, total: usize, number: u64 },
    };

    fn send(p: ?Progress, e: Event) void {
        if (p) |x| x.call(x.context, e);
    }
};

pub const Action = enum {
    /// Not here yet.
    create,
    /// Here, with something to add: comments, the state, the number.
    update,
    /// Here, and nothing new.
    unchanged,
};

/// An imported issue as it is here.
pub const Local = struct {
    /// The full ID.
    id: []const u8,
    tip: Oid,
    number: ?u64,
    title: []const u8,
    state: core_fmt.State,
    /// The state was last set by the import (the root, or a commit with
    /// `Provider-ID`), so a remote change of state may follow.
    state_by_import: bool,
    /// The `Provider-Comment-ID`s it has.
    comment_ids: []const []const u8,
};

/// The commit a comment was in its author's clone, when they sent it
/// through the forge (a `comment=` marker on an issue opened there: not a
/// copy the mirror made); null otherwise.
pub fn sentCommit(body: []const u8) ?[]const u8 {
    const mk = mirror_text.strip(body).marker orelse return null;
    if (mk != .comment) return null;
    const oid = mk.comment;
    if (oid.len != 40 and oid.len != 64) return null;
    for (oid) |ch| if (!std.ascii.isHex(ch) or std.ascii.isUpper(ch)) return null;
    return oid;
}

pub const Item = struct {
    remote: contract.Issue,
    action: Action,
    local: ?Local = null,
    /// The UUID it gets: one it had in the clone that sent it (61ed3eb);
    /// null: a new one.
    id: ?[]const u8 = null,
    /// Comments to add on an update; for a create, those the forge
    /// counts (null: it doesn't say).
    new_comments: ?u32 = null,
    /// An update's state change: the remote's.
    state: ?contract.State = null,
    /// Remote and local state differ, and the local one was set here:
    /// left alone.
    state_diverged: bool = false,
    /// The comments read while planning, reused by `apply`.
    comments: ?[]const contract.Comment = null,
};

pub const Plan = struct {
    repository: contract.Repository,
    state: contract.StateFilter,
    /// By remote number.
    items: []Item,
    /// Listed by the forge with the issues, not imported.
    pull_requests: u32,

    pub fn count(p: Plan, action: Action) usize {
        var n: usize = 0;
        for (p.items) |i| n += @intFromBool(i.action == action);
        return n;
    }
};

pub const Done = struct {
    number: u64,
    /// The full ID here.
    id: []const u8,
    title: []const u8,
    action: Action,
    comments: u32 = 0,
    /// A close or reopen it wrote.
    state: ?contract.State = null,
    labels_dropped: []const []const u8 = &.{},
    /// Blank or refused comments not written.
    comments_skipped: u32 = 0,
};

pub const Failure = struct {
    number: u64,
    /// The full ID, when it got that far.
    id: ?[]const u8,
    err: anyerror,
};

/// Someone the import wrote as an author or assignee: how upstream's
/// export finds the login again (`.git/issue-user-cache.<platform>`).
pub const ResolvedUser = struct {
    login: []const u8,
    id: ?u64,
    name: []const u8,
    email: []const u8,
};

pub const Result = struct {
    done: []const Done,
    failures: []const Failure,
    /// Selected items not written because the run stopped.
    not_reached: usize = 0,
    /// Why it stopped early: the source's error (rate limit, network) or
    /// Canceled; `problem` the source's words.
    stopped: ?anyerror = null,
    problem: []const u8 = "",
    users: []const ResolvedUser = &.{},

    pub fn count(r: Result, action: Action) usize {
        var n: usize = 0;
        for (r.done) |d| n += @intFromBool(d.action == action);
        return n;
    }
};

pub fn Importer(comptime B: type, comptime S: type) type {
    contract.assertSource(S);
    return struct {
        const Self = @This();
        const Repo = repo_mod.Repo(B);

        pub const Error = Repo.Error || contract.SourceError;

        repo: Repo,
        source: *S,
        users: std.StringHashMapUnmanaged(ResolvedUser) = .empty,
        /// `.gitissuez`, for its people; with the name of the mirror this
        /// source is in it.
        people: ?*const repo_config.RepoConfig = null,
        mirror_name: []const u8 = "",
        /// Priority and workflow state from prefixed labels (a mirror's).
        label_map: ?labels_mod.Map = null,
        /// Rewrites texts on the way in (a mirror's `#n` references).
        text_in: ?TextIn = null,

        pub const TextIn = struct {
            context: ?*const anyopaque,
            call: *const fn (
                context: ?*const anyopaque,
                arena: Allocator,
                t: []const u8,
            ) Allocator.Error![]const u8,
        };

        fn textIn(self: *const Self, arena: Allocator, t: []const u8) Allocator.Error![]const u8 {
            const f = self.text_in orelse return t;
            return f.call(f.context, arena, t);
        }

        pub fn init(repo: Repo, source: *S) Self {
            return .{ .repo = repo, .source = source };
        }

        fn canceled(options: Options) bool {
            const c = options.cancel orelse return false;
            return c.load(.acquire);
        }

        /// Every remote issue in `options.state` with what it would get.
        pub fn plan(self: *Self, arena: Allocator, options: Options) Error!Plan {
            const r = self.source.repository();
            // What this repository has: imported issues by number.
            const locals = try self.repo.loadAll(arena);
            var by_number: std.AutoHashMapUnmanaged(u64, Local) = .empty;
            for (locals) |issue| {
                if (issue.deleted) continue;
                // Every forge it is on: imported from one, exported to others.
                for (issue.provider_ids) |pid| {
                    const n = r.numberOf(pid) orelse continue;
                    // Two issues for one remote one: the first stays the one.
                    if (by_number.contains(n)) continue;
                    try by_number.put(arena, n, try localOf(arena, issue, r));
                }
            }

            var items: std.ArrayList(Item) = .empty;
            var pull_requests: u32 = 0;
            var cursor: ?[]const u8 = null;
            while (true) {
                if (canceled(options)) return error.Canceled;
                const page = try self.source.issues(arena, .{
                    .state = options.state,
                    .cursor = cursor,
                });
                for (page.issues) |remote| {
                    if (remote.pull_request) {
                        pull_requests += 1;
                        continue;
                    }
                    try items.append(arena, .{ .remote = remote, .action = .create });
                }
                Progress.send(options.progress, .{ .listed = .{ .issues = items.items.len } });
                cursor = page.next orelse break;
            }
            std.mem.sort(Item, items.items, {}, byNumber);

            var to_check: usize = 0;
            for (items.items) |it| if (by_number.contains(it.remote.number)) {
                to_check += 1;
            };
            var checked: usize = 0;
            for (items.items) |*it| {
                const remote = it.remote;
                const local = by_number.get(remote.number) orelse {
                    it.new_comments = remote.comments;
                    continue;
                };
                it.local = local;
                // A deletion and a new comment can leave the count unchanged.
                if (canceled(options)) return error.Canceled;
                const cs = try self.source.comments(arena, remote.number);
                it.comments = cs;
                const new = countNew(r, cs, local.comment_ids);
                checked += 1;
                Progress.send(options.progress, .{ .checked = .{
                    .done = checked,
                    .total = to_check,
                } });
                it.new_comments = new;
                const local_closed = !local.state.isOpen();
                const remote_closed = remote.state == .closed;
                if (local_closed != remote_closed) {
                    if (local.state_by_import)
                        it.state = remote.state
                    else
                        it.state_diverged = true;
                }
                const anything = new > 0 or it.state != null;
                it.action = if (anything) .update else .unchanged;
            }
            return .{
                .repository = r,
                .state = options.state,
                .items = items.items,
                .pull_requests = pull_requests,
            };
        }

        /// Writes the items of `p` that `selected` marks (all when null;
        /// one flag per item). `unchanged` items are skipped. Source errors
        /// stop the run (`Result.stopped`); a write that fails is a
        /// `Failure` and the run goes on.
        pub fn apply(
            self: *Self,
            arena: Allocator,
            p: Plan,
            selected: ?[]const bool,
            options: Options,
        ) Allocator.Error!Result {
            if (selected) |s| std.debug.assert(s.len == p.items.len);
            var done: std.ArrayList(Done) = .empty;
            var failures: std.ArrayList(Failure) = .empty;
            var total: usize = 0;
            for (p.items, 0..) |it, i| {
                if (selected) |s| if (!s[i]) continue;
                if (it.action != .unchanged) total += 1;
            }
            var result: Result = .{ .done = &.{}, .failures = &.{} };
            var n: usize = 0;
            for (p.items, 0..) |it, i| {
                if (selected) |s| if (!s[i]) continue;
                if (it.action == .unchanged) continue;
                if (canceled(options)) {
                    result.stopped = error.Canceled;
                    result.not_reached = total - n;
                    break;
                }
                var id: ?[]const u8 = if (it.local) |l| l.id else null;
                const written = switch (it.action) {
                    .create => self.create(arena, p.repository, it, &id),
                    .update => self.update(arena, p.repository, it),
                    .unchanged => unreachable,
                };
                n += 1;
                Progress.send(options.progress, .{ .applied = .{
                    .done = n,
                    .total = total,
                    .number = it.remote.number,
                } });
                if (written) |d| {
                    try done.append(arena, d);
                } else |err| {
                    if (isSourceError(err)) {
                        // The source is what failed: the rest would too.
                        result.stopped = err;
                        result.problem = try arena.dupe(u8, self.source.problem());
                        result.not_reached = total - n;
                        try failures.append(arena, .{
                            .number = it.remote.number,
                            .id = id,
                            .err = err,
                        });
                        break;
                    }
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try failures.append(arena, .{
                        .number = it.remote.number,
                        .id = id,
                        .err = err,
                    });
                }
            }
            result.done = done.items;
            result.failures = failures.items;
            var users: std.ArrayList(ResolvedUser) = .empty;
            var it = self.users.valueIterator();
            while (it.next()) |u| try users.append(arena, u.*);
            std.mem.sort(ResolvedUser, users.items, {}, struct {
                fn lt(_: void, a: ResolvedUser, b: ResolvedUser) bool {
                    return std.mem.lessThan(u8, a.login, b.login);
                }
            }.lt);
            result.users = users.items;
            return result;
        }

        /// One remote issue imported as new, with its comments and close;
        /// `number` its `X-Number` or null. What a mirror's pull uses for an
        /// issue someone opened on a forge.
        pub fn importOne(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            remote: contract.Issue,
            comments: ?[]const contract.Comment,
        ) Error!Done {
            return self.importAs(arena, r, remote, comments, null);
        }

        /// `importOne`, under the UUID `uuid` when given: an issue its
        /// author sent through the forge from their clone, where it has
        /// that UUID.
        pub fn importAs(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            remote: contract.Issue,
            comments: ?[]const contract.Comment,
            uuid: ?[]const u8,
        ) Error!Done {
            var id: ?[]const u8 = null;
            return self.create(arena, r, .{
                .id = uuid,
                .remote = remote,
                .action = .create,
                .comments = comments,
            }, &id);
        }

        /// Name and email of a remote user, as the import writes them.
        pub fn identity(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            u: contract.User,
            t: contract.Time,
        ) Error!Signature {
            return self.signature(arena, r, u, t);
        }

        fn create(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            it: Item,
            id_out: *?[]const u8,
        ) Error!Done {
            const remote = it.remote;
            const author = try self.signature(arena, r, remote.author, remote.created);
            var labels: std.ArrayList([]const u8) = .empty;
            var dropped: std.ArrayList([]const u8) = .empty;
            var priority: ?core_fmt.Priority = null;
            var workflow: ?[]const u8 = null;
            var remote_labels = remote.labels;
            if (self.label_map) |m| {
                const sp = try labels_mod.split(arena, remote.labels, m);
                remote_labels = sp.plain;
                priority = sp.priority;
                workflow = sp.workflow;
            }
            for (remote_labels) |l| {
                const t = std.mem.trim(u8, l, " \t");
                if (t.len == 0) continue;
                if (labels_fmt.validate(t)) |_|
                    try labels.append(arena, t)
                else |_|
                    try dropped.append(arena, l);
            }
            var assignees: std.ArrayList(fields_fmt.Assignee) = .empty;
            for (remote.assignees) |a| {
                const u = try self.resolve(arena, r, a);
                if (core_fmt.checkEmail(u.email) != null) continue;
                try assignees.append(arena, .byEmail(u.email));
            }
            const spec: repo_mod.CreateSpec = .{
                .title = try oneLine(arena, remote.title, remote.number),
                .body = try self.textIn(arena, remote.body),
                .labels = labels.items,
                .assignees = assignees.items,
                .milestone = if (remote.milestone) |m| try self.milestoneFor(arena, m) else null,
                .id = it.id,
                .priority = priority,
                .workflow = workflow,
                .original = .{ .provider_id = try r.providerId(arena, remote.number) },
                .author = author,
            };
            const created = try self.repo.create(arena, spec, .{});
            id_out.* = created.id;
            var d: Done = .{
                .number = remote.number,
                .id = created.id,
                .title = spec.title,
                .action = .create,
                .labels_dropped = dropped.items,
            };
            const comments = it.comments orelse if (remote.comments == 0)
                &.{}
            else
                try self.source.comments(arena, remote.number);
            const closing = remote.state == .closed;
            try self.writeTimeline(arena, r, created.id, remote, comments, &.{}, closing, &d);
            return d;
        }

        /// A remote milestone as `--milestone` takes a name: the one open
        /// catalog milestone with it, linked, else the name as text.
        fn milestoneFor(
            self: *Self,
            arena: Allocator,
            name: []const u8,
        ) Error!?repo_mod.MilestoneEdit {
            const t = oneLineOrNull(name) orelse return null;
            const catalog = milestone_mod.Catalog(B).fromRepo(self.repo);
            return switch (try catalog.choose(arena, .{ .name = t })) {
                .ok => |c| c.edit(),
                // A completed or retired one takes no new open issue.
                .refused => .named(t),
            };
        }

        fn update(self: *Self, arena: Allocator, r: contract.Repository, it: Item) Error!Done {
            const remote = it.remote;
            const local = it.local.?;
            var d: Done = .{
                .number = remote.number,
                .id = local.id,
                .title = local.title,
                .action = .update,
            };
            const comments: []const contract.Comment = if ((it.new_comments orelse 1) > 0)
                it.comments orelse try self.source.comments(arena, remote.number)
            else
                &.{};
            const have = local.comment_ids;
            const state = it.state != null;
            try self.writeTimeline(arena, r, local.id, remote, comments, have, state, &d);
            return d;
        }

        /// The comments `have` doesn't have, oldest first, and with
        /// `state` the remote's state change where its time puts it.
        fn writeTimeline(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            id: []const u8,
            remote: contract.Issue,
            comments: []const contract.Comment,
            have: []const []const u8,
            state: bool,
            d: *Done,
        ) Error!void {
            var state_pending = state;
            const state_at = stateTime(remote).seconds;
            for (comments) |c| {
                if (state_pending and c.created.seconds > state_at) {
                    try self.writeState(arena, r, id, remote);
                    d.state = remote.state;
                    state_pending = false;
                }
                const cid = try r.commentId(arena, c.id);
                if (haveComment(r, have, c.id)) continue;
                if (std.mem.trim(u8, c.body, " \t\r\n").len == 0) {
                    d.comments_skipped += 1;
                    continue;
                }
                const author = try self.signature(arena, r, c.author, c.created);
                if (self.repo.comment(arena, id, .{
                    .text = try self.textIn(arena, c.body),
                    .original = .{ .provider_comment_id = cid, .sent_commit = sentCommit(c.body) },
                    .author = author,
                }, .{})) |_| {
                    d.comments += 1;
                } else |err| switch (err) {
                    error.TooLong, error.InvalidText => d.comments_skipped += 1,
                    else => |e| return e,
                }
            }
            if (state_pending) {
                try self.writeState(arena, r, id, remote);
                d.state = remote.state;
            }
        }

        /// When the remote's state was set: its close time, else (a
        /// reopen has none of its own) its last update.
        fn stateTime(remote: contract.Issue) contract.Time {
            if (remote.state == .closed) return remote.closed orelse remote.updated orelse
                remote.created;
            return remote.updated orelse remote.created;
        }

        fn writeState(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            id: []const u8,
            remote: contract.Issue,
        ) Error!void {
            const closing = remote.state == .closed;
            const who = if (closing) remote.closed_by orelse remote.author else remote.author;
            const when = stateTime(remote);
            _ = try self.repo.setState(arena, id, .{
                .state = if (closing) .closed else .open,
                .reason = if (!closing) null else if (remote.state_reason) |sr|
                    sr.reason()
                else
                    null,
                .original = .{ .provider_id = try r.providerId(arena, remote.number) },
                .author = try self.signature(arena, r, who, when),
            }, .{});
        }

        /// Name and email of a remote user, looked up once per run.
        fn resolve(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            u: contract.User,
        ) Error!ResolvedUser {
            if (self.users.get(u.login)) |known| return known;
            var full = u;
            // `.gitissuez`'s people: one identity across forges.
            if (self.people) |cfg| if (cfg.personOn(self.mirror_name, u.login)) |p| {
                if (p.name) |n| full.name = n;
                if (p.email) |e| full.email = e;
            };
            if (u.name == null or u.email == null) if (!std.mem.eql(u8, u.login, "ghost")) {
                if (try self.source.user(arena, u.login)) |looked| {
                    if (full.name == null) full.name = looked.name;
                    if (full.email == null) full.email = looked.email;
                    if (full.id == null) full.id = looked.id;
                }
            };
            const email = if (full.email) |e| if (core_fmt.checkEmail(e) == null and
                identPart(e)) e else null else null;
            const resolved: ResolvedUser = .{
                .login = u.login,
                .id = full.id,
                .name = try identText(arena, full.name orelse u.login, u.login),
                .email = email orelse try noreplyEmail(arena, r, u.login),
            };
            try self.users.put(arena, u.login, resolved);
            return resolved;
        }

        fn signature(
            self: *Self,
            arena: Allocator,
            r: contract.Repository,
            u: contract.User,
            t: contract.Time,
        ) Error!Signature {
            const who = try self.resolve(arena, r, u);
            return .{
                .name = who.name,
                .email = who.email,
                .time = t.seconds,
                .tz_offset_minutes = t.offset_minutes,
            };
        }

        fn localOf(
            arena: Allocator,
            issue: issue_model.Issue,
            r: contract.Repository,
        ) Allocator.Error!Local {
            var ids: std.ArrayList([]const u8) = .empty;
            var by_import = if (issue.origin_provider_id) |pid| r.numberOf(pid) != null else false;
            for (issue.comments) |c| {
                if (c.provider_comment_id) |cid| if (r.commentNumber(cid) != null) {
                    if (!contains(ids.items, cid)) try ids.append(arena, cid);
                };
                // A merge restates the state; it doesn't set it.
                if (c.state_change != null and !c.is_merge) {
                    by_import = if (c.provider_id) |pid| r.numberOf(pid) != null else false;
                }
            }
            return .{
                .id = issue.id,
                .tip = issue.tip,
                .number = issue.number,
                .title = issue.title,
                .state = issue.state,
                .state_by_import = by_import,
                .comment_ids = ids.items,
            };
        }
    };
}

fn isSourceError(err: anyerror) bool {
    return switch (err) {
        error.ToolMissing,
        error.NotSignedIn,
        error.NotFound,
        error.Forbidden,
        error.RateLimited,
        error.Network,
        error.BadResponse,
        error.Canceled,
        => true,
        else => false,
    };
}

fn byNumber(_: void, a: Item, b: Item) bool {
    return a.remote.number < b.remote.number;
}

/// Whether `list` has `s`.
pub fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Comment `id` of `r` among the recorded IDs: by number, as `r` matches
/// them (one recorded with another spelling of the owner is the same).
fn haveComment(r: contract.Repository, have: []const []const u8, id: u64) bool {
    for (have) |x| if (r.commentNumber(x) == id) return true;
    return false;
}

fn countNew(
    r: contract.Repository,
    comments: []const contract.Comment,
    have: []const []const u8,
) u32 {
    var n: u32 = 0;
    for (comments) |c| {
        if (std.mem.trim(u8, c.body, " \t\r\n").len == 0) continue;
        if (!haveComment(r, have, c.id)) n += 1;
    }
    return n;
}

/// Upstream's fallback: `<login>@users.noreply.github.com`; for Gitea and
/// Forgejo the instance's own form, `<login>@noreply.<host>`.
pub fn noreplyEmail(
    arena: Allocator,
    r: contract.Repository,
    login: []const u8,
) Allocator.Error![]const u8 {
    const clean = try identText(arena, login, "user");
    var buf: std.ArrayList(u8) = .empty;
    for (clean) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '+' => try buf.append(arena, c),
        else => try buf.append(arena, '-'),
    };
    const host_end = std.mem.findAny(u8, r.host, ":/") orelse r.host.len;
    return switch (r.forge) {
        .github => std.fmt.allocPrint(arena, "{s}@users.noreply.github.com", .{buf.items}),
        .gitea, .forgejo => std.fmt.allocPrint(arena, "{s}@noreply.{s}", .{
            buf.items, r.host[0..host_end],
        }),
    };
}

fn identPart(s: []const u8) bool {
    for (s) |c| switch (c) {
        '<', '>', '\n', '\r', 0 => return false,
        else => {},
    };
    return true;
}

/// Text git takes in a name: no `<`, `>` or line breaks; `fallback` when
/// nothing is left.
fn identText(arena: Allocator, s: []const u8, fallback: []const u8) Allocator.Error![]const u8 {
    if (identPart(s) and std.mem.trim(u8, s, " \t").len > 0) return std.mem.trim(u8, s, " \t");
    var out: std.ArrayList(u8) = .empty;
    for (s) |c| switch (c) {
        '<', '>', '\n', '\r', 0 => try out.append(arena, ' '),
        else => try out.append(arena, c),
    };
    const t = std.mem.trim(u8, out.items, " \t");
    return if (t.len == 0) fallback else t;
}

/// A title on one line; a blank one gets the number.
fn oneLine(arena: Allocator, s: []const u8, number: u64) Allocator.Error![]const u8 {
    if (oneLineOrNull(s)) |t| {
        if (std.mem.findAny(u8, t, "\r\n") == null) return t;
        const out = try arena.dupe(u8, t);
        for (out) |*c| if (c.* == '\r' or c.* == '\n') {
            c.* = ' ';
        };
        return out;
    }
    return std.fmt.allocPrint(arena, "Issue #{d}", .{number});
}

fn oneLineOrNull(s: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, " \t\r\n");
    return if (t.len == 0) null else t;
}

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const FakeSource = @import("FakeSource.zig");
const TestRepo = @import("../engine/test_repo.zig").TestRepo;

fn at(seconds: i64) contract.Time {
    return .{ .seconds = seconds };
}

const octocat: contract.User = .{ .login = "octocat", .id = 1 };
const hubot: contract.User = .{
    .login = "hubot",
    .id = 2,
    .name = "Hubot",
    .email = "hubot@example.com",
};

const fixture_issues = [_]contract.Issue{
    .{
        .number = 1,
        .title = "Crash on start",
        .body = "It crashes.",
        .author = octocat,
        .created = at(1_000),
        .labels = &.{ "bug", "a,b" },
        .assignees = &.{hubot},
        .milestone = "v1",
        .comments = 2,
    },
    .{
        .number = 2,
        .title = "Use tabs",
        .author = hubot,
        .created = at(2_000),
        .state = .closed,
        .state_reason = .not_planned,
        .closed_by = octocat,
        .closed = at(3_000),
        .comments = 0,
    },
    .{
        .number = 3,
        .title = "Fix it",
        .author = octocat,
        .created = at(2_500),
        .pull_request = true,
    },
};

const fixture_comments = [_]FakeSource.NumberedComment{
    .{ .number = 1, .comment = .{
        .id = 11,
        .author = hubot,
        .body = "Same here",
        .created = at(1_100),
    } },
    .{ .number = 1, .comment = .{
        .id = 12,
        .author = octocat,
        .body = "  ",
        .created = at(1_200),
    } },
};

const fixture_users = [_]contract.User{.{ .login = "octocat", .id = 1, .name = "The Octocat" }};

fn fixture() FakeSource {
    return .{
        .issue_list = &fixture_issues,
        .comment_list = &fixture_comments,
        .users = &fixture_users,
    };
}

test "import: a milestone the catalog has, open, is linked" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(22);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(repo);
    const v1 = try cat.create(arena, .{ .name = "v1" }, .{});
    var src = fixture();
    var imp = Importer(GitSim, FakeSource).init(repo, &src);
    const r = try imp.apply(arena, try imp.plan(arena, .{ .state = .all }), null, .{});
    const one = (try repo.find(arena, r.done[0].id)).?;
    try testing.expectEqualStrings(v1.id, one.milestone_id.?);
    try testing.expectEqualStrings("v1", one.milestone.?);
}

test "import, then import again" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(21);
    var src = fixture();
    var imp = Importer(GitSim, FakeSource).init(repo, &src);

    const p = try imp.plan(arena, .{ .state = .all });
    try testing.expectEqual(@as(usize, 2), p.items.len);
    try testing.expectEqual(@as(u32, 1), p.pull_requests);
    try testing.expectEqual(@as(usize, 2), p.count(.create));

    const r = try imp.apply(arena, p, null, .{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(@as(usize, 2), r.count(.create));
    try testing.expectEqual(@as(u32, 1), r.done[0].comments);
    try testing.expectEqual(@as(u32, 1), r.done[0].comments_skipped);
    try testing.expectEqualStrings("a,b", r.done[0].labels_dropped[0]);
    try testing.expectEqual(contract.State.closed, r.done[1].state.?);

    const one = (try repo.find(arena, r.done[0].id)).?;
    try testing.expectEqualStrings("Crash on start", one.title);
    try testing.expectEqualStrings("It crashes.", one.description);
    try testing.expectEqualStrings("github:octo/demo#1", one.field("Provider-ID").?);
    try testing.expectEqualStrings("The Octocat", one.author.name);
    try testing.expectEqualStrings("octocat@users.noreply.github.com", one.author.email);
    try testing.expectEqual(@as(i64, 1_000), one.author.time);
    try testing.expectEqualStrings("bug", one.labels[0]);
    try testing.expectEqualStrings("hubot@example.com", one.assignees[0].email);
    try testing.expectEqualStrings("v1", one.milestone.?);
    // No catalog milestone with that name: the name only.
    try testing.expect(one.milestone_id == null);
    const cid = one.comments[0].provider_comment_id.?;
    try testing.expectEqualStrings("github:octo/demo#comment-11", cid);
    try testing.expectEqualStrings("Hubot", one.comments[0].author.name);

    // Comments before the close come before it, later ones after.
    try testing.expectEqual(@as(usize, 1), one.comments.len);

    const two = (try repo.find(arena, r.done[1].id)).?;
    try testing.expectEqualStrings("closed", two.state.text());
    try testing.expectEqualStrings("wontfix", two.field("Reason").?);
    const close = two.comments[two.comments.len - 1];
    try testing.expectEqualStrings("The Octocat", close.author.name);
    try testing.expectEqual(@as(i64, 3_000), close.author.time);

    // Nothing new: nothing to do.
    const again = try imp.plan(arena, .{ .state = .all });
    try testing.expectEqual(@as(usize, 2), again.count(.unchanged));
    const r2 = try imp.apply(arena, again, null, .{});
    try testing.expectEqual(@as(usize, 0), r2.done.len);

    // A new comment, and #1 closed remotely.
    var list = src.issue_list[0..2].*;
    list[0].state = .closed;
    list[0].closed = at(3_500);
    list[0].comments = 3;
    src.issue_list = &list;
    const more = fixture_comments ++ [_]FakeSource.NumberedComment{.{ .number = 1, .comment = .{
        .id = 13,
        .author = hubot,
        .body = "Fixed",
        .created = at(4_000),
    } }};
    src.comment_list = &more;
    const third = try imp.plan(arena, .{ .state = .all });
    try testing.expectEqual(Action.update, third.items[0].action);
    try testing.expectEqual(@as(?u32, 1), third.items[0].new_comments);
    try testing.expectEqual(contract.State.closed, third.items[0].state.?);
    const r3 = try imp.apply(arena, third, null, .{});
    try testing.expectEqual(@as(usize, 1), r3.done.len);
    try testing.expectEqual(@as(u32, 1), r3.done[0].comments);
    const one_after = (try repo.find(arena, r.done[0].id)).?;
    try testing.expectEqualStrings("closed", one_after.state.text());
    // The close at its time: before the comment made after it.
    try testing.expectEqual(@as(usize, 3), one_after.comments.len);
    try testing.expectEqualStrings("closed", one_after.comments[1].state_change.?.text());
    try testing.expectEqual(@as(i64, 3_500), one_after.comments[1].author.time);
    const later = one_after.comments[2].provider_comment_id.?;
    try testing.expectEqualStrings("github:octo/demo#comment-13", later);
}

test "a state changed here stays" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(22);
    var src = fixture();
    var imp = Importer(GitSim, FakeSource).init(repo, &src);
    const p = try imp.plan(arena, .{ .state = .all });
    const r = try imp.apply(arena, p, &.{ false, true }, .{});
    try testing.expectEqual(@as(usize, 1), r.done.len);
    try testing.expectEqual(@as(u64, 2), r.done[0].number);
    // Reopened here: a remote close doesn't undo it.
    _ = try repo.setState(arena, r.done[0].id, .{ .state = .open }, .{});
    const again = try imp.plan(arena, .{ .state = .all });
    try testing.expectEqual(Action.create, again.items[0].action);
    try testing.expectEqual(Action.unchanged, again.items[1].action);
    try testing.expect(again.items[1].state_diverged);
}

test "an issue upstream imported is linked, not imported again" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(23);
    // As upstream writes it: Provider-ID on the root, no number.
    const c = try repo.create(arena, .{
        .title = "Crash on start",
        .original = .{ .provider_id = "github:octo/demo#1" },
    }, .{});
    _ = try repo.comment(arena, c.id, .{
        .text = "Same here",
        .original = .{ .provider_comment_id = "github:octo/demo#comment-11" },
    }, .{});
    var src = fixture();
    src.issue_list = src.issue_list[0..1];
    var imp = Importer(GitSim, FakeSource).init(repo, &src);
    const p = try imp.plan(arena, .{});
    // Nothing new: no comment to add, and no number given any more.
    try testing.expectEqual(Action.unchanged, p.items[0].action);
    try testing.expectEqual(@as(?u32, 0), p.items[0].new_comments);
    const issue = (try repo.find(arena, c.id)).?;
    try testing.expectEqual(@as(usize, 1), issue.comments.len);
}

test "import from another instance: its IDs name it; upstream's still link" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(24);
    // Imported before, as upstream's `--url` writes it: no instance.
    const old = try repo.create(arena, .{
        .title = "Crash on start",
        .original = .{ .provider_id = "forgejo:octo/demo#1" },
    }, .{});
    var src = fixture();
    // As `import --url https://git.example.com forgejo:octo/demo` names it.
    src.repo = .{
        .forge = .forgejo,
        .host = "git.example.com",
        .owner = "octo",
        .name = "demo",
        .upstream_ids = true,
    };
    var imp = Importer(GitSim, FakeSource).init(repo, &src);
    const p = try imp.plan(arena, .{ .state = .all });
    try testing.expect(p.items[0].action != .create);
    try testing.expectEqual(Action.create, p.items[1].action);
    const r = try imp.apply(arena, p, null, .{});
    const new = for (r.done) |d| {
        if (d.number == 2) break d;
    } else unreachable;
    try testing.expect(!std.mem.eql(u8, new.id, old.id));
    const two = (try repo.find(arena, new.id)).?;
    const pid = two.field("Provider-ID").?;
    try testing.expectEqualStrings("forgejo:git.example.com/octo/demo#2", pid);
    // Not Codeberg's #2.
    const codeberg = try contract.Repository.parseUrl("forgejo:octo/demo");
    for (two.provider_ids) |id| try testing.expect(codeberg.numberOf(id) == null);
}

test "a source failure stops the run; the next run completes it" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(24);
    var src = fixture();
    var imp = Importer(GitSim, FakeSource).init(repo, &src);
    const p = try imp.plan(arena, .{ .state = .all });
    // The comments of #1, after its root is written.
    src.fail_at = .{ .call = src.calls + 1, .err = error.RateLimited };
    const r = try imp.apply(arena, p, null, .{});
    try testing.expectEqual(error.RateLimited, r.stopped.?);
    try testing.expectEqualStrings("injected failure", r.problem);
    try testing.expectEqual(@as(usize, 1), r.failures.len);
    try testing.expectEqual(@as(usize, 1), r.not_reached);
    src.fail_at = null;
    const again = try imp.plan(arena, .{ .state = .all });
    try testing.expectEqual(Action.update, again.items[0].action);
    try testing.expectEqual(Action.create, again.items[1].action);
    const r2 = try imp.apply(arena, again, null, .{});
    try testing.expectEqual(@as(usize, 0), r2.failures.len);
    const one = (try repo.find(arena, r.failures[0].id.?)).?;
    try testing.expectEqual(@as(usize, 1), one.comments.len);
}

test "cancel" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(25);
    var src = fixture();
    var imp = Importer(GitSim, FakeSource).init(repo, &src);
    var flag: std.atomic.Value(bool) = .init(false);
    const p = try imp.plan(arena, .{ .state = .all, .cancel = &flag });
    flag.store(true, .release);
    try testing.expectError(error.Canceled, imp.plan(arena, .{ .cancel = &flag }));
    const r = try imp.apply(arena, p, null, .{ .cancel = &flag });
    try testing.expectEqual(error.Canceled, r.stopped.?);
    try testing.expectEqual(@as(usize, 2), r.not_reached);
}

test noreplyEmail {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const gh = try contract.Repository.parse("github:o/r");
    try testing.expectEqualStrings(
        "dependabot-bot-@users.noreply.github.com",
        try noreplyEmail(a, gh, "dependabot[bot]"),
    );
    var fj = try contract.Repository.parse("forgejo:o/r");
    fj.host = "git.example.com:3000";
    try testing.expectEqualStrings("ada@noreply.git.example.com", try noreplyEmail(a, fj, "ada"));
}
