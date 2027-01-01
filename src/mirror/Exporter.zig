//! The push half of a mirror run, and `git issue export`: wherever one
//! forge differs from this repository, make it this repository's.
//!
//! - An issue that isn't there is created, with a marker, who opened it
//!   and where, and links to its other copies; then upstream's record
//!   (`Record export to <Forge> #n`, `Provider-ID`) is written here.
//! - Fields that differ from the mirror's snapshot (or, without one, from
//!   what the forge shows now) are patched in one call.
//! - Comments that aren't there are posted, with a marker and who wrote
//!   them, then recorded (`Record export of comment`, `Provider-Comment-ID`,
//!   `Exported-Commit`); edited ones are edited, deleted ones deleted.
//! - An issue deleted here is deleted there, or closed with a note where
//!   the API can't delete.
//!
//! Every write is followed by its record before the next one. A run that
//! stops in between leaves a marker on the forge: the next run finds it
//! and records it instead of posting again (`pending` for issues, the
//! issue's comments for comments).

const std = @import("std");
const Allocator = std.mem.Allocator;
const ic = @import("../import/contract.zig");
const repo_mod = @import("../engine/repo.zig");
const issue_model = @import("../model/issue.zig");
const state_mod = @import("state.zig");
const milestone_mod = @import("../engine/milestone.zig");
const images_mod = @import("images.zig");
const text = @import("text.zig");
const refs = @import("refs.zig");
const labels_fmt = @import("../format/labels.zig");
const labels_mod = @import("labels.zig");
const object = @import("../backend/object.zig");

const Oid = object.Oid;
const HubIssue = issue_model.Issue;
const fingerprint = state_mod.fingerprint;

/// A body's or a comment's fingerprint without the marker and the
/// header a mirror puts around it: a copy upstream exported without them
/// is the same text, and a new forge's link in the header is no change to it.
/// Line ends count as git keeps them, `\r\n` as `\n`: a forge's CRLF text
/// and its copy here are the same.
pub fn content(t: []const u8) state_mod.Fingerprint {
    return state_mod.textPrint(text.strip(t).text);
}

/// Fingerprint `fp`, of now or by an older run that kept CRs, is that of
/// text `t`'s content.
pub fn sameContent(fp: state_mod.Fingerprint, t: []const u8) bool {
    if (std.mem.eql(u8, &fp, &content(t))) return true;
    return std.mem.eql(u8, &fp, &fingerprint(text.strip(t).text));
}

/// What the forge shows of issue `m`, into its snapshot `s`.
pub fn observe(arena: Allocator, s: *state_mod.Issue, m: ic.Issue) Allocator.Error!void {
    const assignees = try arena.alloc([]const u8, m.assignees.len);
    for (m.assignees, assignees) |a, *o| o.* = a.login;
    s.id = m.id;
    s.title = fingerprint(m.title);
    s.body = content(m.body);
    s.header = fingerprint(text.headerOf(m.body));
    s.state = m.state;
    s.reason = m.state_reason;
    s.labels = m.labels;
    s.assignees = assignees;
    s.milestone = m.milestone;
    s.locked = m.locked orelse s.locked;
    s.updated = if (m.updated) |u| u.seconds else 0;
    s.remote_comments = m.comments orelse 0;
}

/// The state a hub issue has on `forge`: GitHub's takes a reason, from
/// the Reason field, else a done state's name (`duplicate`, `wontfix`).
pub fn desiredState(
    repo: anytype,
    forge: ic.Forge,
    issue: HubIssue,
) struct { ic.State, ?ic.StateReason } {
    if (!repo.isDone(issue)) return .{ .open, null };
    if (forge != .github) return .{ .closed, null };
    const named = switch (issue.state) {
        .other => |o| o,
        else => null,
    };
    const rs = issue.field("Reason") orelse named orelse return .{ .closed, null };
    const reason: ?ic.StateReason = if (std.mem.eql(u8, rs, "completed"))
        .completed
    else if (std.mem.eql(u8, rs, "duplicate"))
        .duplicate
    else if (std.mem.eql(u8, rs, "wontfix") or std.mem.eql(u8, rs, "invalid"))
        .not_planned
    else
        null;
    return .{ .closed, reason };
}

/// A state as a record keeps it: `open`, `closed`, `closed duplicate`.
pub fn stateLabel(st: ic.State, reason: ?ic.StateReason) []const u8 {
    if (st == .open) return "open";
    return if (reason) |r| switch (r) {
        .completed => "closed completed",
        .duplicate => "closed duplicate",
        .not_planned => "closed not_planned",
    } else "closed";
}

pub const Options = struct {
    /// Issues imported from another forge are exported too. Upstream's
    /// `export` skips them unless `--cross-platform`; a mirror never does.
    cross_platform: bool = true,
    dry_run: bool = false,
    /// Forge writes in one run; the next run goes on.
    max_writes: u32 = 500,
    budget: ?*ic.WriteBudget = null,
    /// Issues deleted here are deleted (or closed) there.
    deletions: bool = true,
    /// `@login` from this repository's logins (the default mirror's) to
    /// this forge's; null leaves mentions as they are.
    mentions: ?refs.Mentions = null,
    /// `attachment:<uuid>` links as this forge's URLs; null leaves them.
    images: ?images_mod.Out = null,
    /// Priority and workflow state as prefixed labels; null: not sent.
    labels: ?labels_mod.Map = null,
    /// Where `#n` of an issue not on this forge points: the default
    /// mirror's copy. Null leaves such references as they are.
    default_mirror: ?ic.Repository = null,
    /// The mirrors' repositories: a `Provider-ID` without an instance
    /// (upstream's) links to the one whose IDs it matches.
    repositories: []const ic.Repository = &.{},
    /// Assignee emails to logins on this forge; null leaves the ones it
    /// can't tell from a noreply address out.
    logins: ?Logins = null,
    progress: ?Progress = null,
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Only these issues, by ID (a mirror run's `only`); null: every one.
    only: ?*const std.StringHashMapUnmanaged(void) = null,
    hold: ?*const std.StringHashMapUnmanaged(void) = null,
    /// A dry run's: copies its pull would link (issue UUID → number here),
    /// so they show as updated, not created.
    would_link: ?*const std.StringHashMapUnmanaged(u64) = null,
    /// A dry run's: the state as its pull left it (transferred, deleted
    /// there), to preview the push against instead of the saved one.
    preview: ?*const state_mod.State = null,
};

pub const Logins = struct {
    context: ?*anyopaque = null,
    call: *const fn (context: ?*anyopaque, email: []const u8) ?[]const u8,
};

pub const Progress = struct {
    context: ?*anyopaque = null,
    call: *const fn (context: ?*anyopaque, done: usize, total: usize) void,
};

pub const Action = enum { created, updated, deleted, unchanged, skipped };

pub const Done = struct {
    /// The hub issue.
    id: []const u8,
    title: []const u8,
    /// Its number on the forge.
    number: ?u64,
    action: Action,
    /// Fields patched (title, body, state, labels, assignees, milestone,
    /// lock).
    fields: []const []const u8 = &.{},
    /// New comments not posted: the issue is locked (a forge's moderation
    /// holds there too), until it is unlocked.
    comments_held: u32 = 0,
    comments_posted: u32 = 0,
    comments_edited: u32 = 0,
    comments_deleted: u32 = 0,
    /// Found by their marker after a run that stopped: recorded, not posted.
    repaired: u32 = 0,
    /// Assignees with no login there.
    unassigned: []const []const u8 = &.{},

    fn of(issue: HubIssue, number: ?u64, action: Action) Done {
        return .{ .id = issue.id, .title = issue.title, .number = number, .action = action };
    }
};

pub const Failure = struct {
    id: []const u8,
    number: ?u64,
    err: anyerror,
    problem: []const u8,
    /// The forge refused it for good (a 422; Forgejo's 412 to a close
    /// with open dependencies; a 403 of that issue's): the rest landed,
    /// and the next run sends it again.
    refused: bool = false,
    /// A close Forgejo refused (412) for a dependency that was open: once
    /// that is closed or gone there, it goes.
    waits: bool = false,
};

pub const Result = struct {
    target: []const u8,
    repository: ic.Repository,
    done: []const Done,
    failures: []const Failure,
    writes: u32,
    /// Why it stopped early: the write budget (`error.WriteBudget`), a
    /// rate limit, the network, Canceled; issues left for the next run.
    stopped: ?anyerror = null,
    problem: []const u8 = "",
    not_reached: usize = 0,
    /// A snapshot that didn't parse was dropped and rebuilt.
    state_rebuilt: bool = false,

    pub fn count(r: Result, a: Action) usize {
        var n: usize = 0;
        for (r.done) |d| n += @intFromBool(d.action == a);
        return n;
    }
};

pub fn Exporter(comptime B: type, comptime F: type) type {
    ic.assertForge(F);
    return struct {
        const Self = @This();
        const Repo = repo_mod.Repo(B);
        const Store = state_mod.Store(B);

        pub const Error = Repo.Error || ic.SourceError || Store.Error || error{WriteBudget};

        repo: Repo,
        forge: *F,
        /// The mirror's name, for its state ref: `github`, `codeberg`.
        name: []const u8,

        pub fn init(repo: Repo, forge: *F, name: []const u8) Self {
            return .{ .repo = repo, .forge = forge, .name = name };
        }

        const Run = struct {
            self: *Self,
            arena: Allocator,
            options: Options,
            r: ic.Repository,
            state: state_mod.State,
            account: ic.User,
            verified_account: bool,
            /// Every issue here, for `#n` references.
            issues: []const HubIssue = &.{},
            /// Of `issues`, the first not deleted with each number on the
            /// default mirror (`refTarget`).
            by_default_number: std.AutoHashMapUnmanaged(u64, usize) = .empty,
            /// An issue's failure the run words itself (a close it holds),
            /// in place of the forge's last words.
            note: ?[]const u8 = null,
            /// The issue's failure is `Failure.waits`.
            waits: bool = false,
            /// The last `desiredBody` or `desiredComment` was cut (`fit`).
            cut: bool = false,
            /// The issue's Forbidden is `heldCreate`'s, not the forge's.
            held_create: bool = false,
            /// `holdsClose`'s, made on its first call.
            held_closes: ?std.StringHashMapUnmanaged(void) = null,
            /// `madeBeforeOnce`'s.
            made_before: ?std.StringHashMapUnmanaged(ic.Issue) = null,
            /// `madeBefore`'s failure, the run's: each issue that needs it
            /// fails with it, and the search isn't run again.
            made_before_failed: ?struct { err: Error, problem: []const u8 } = null,
            /// The issue's failure is the search's (`madeBeforeOnce`): its
            /// 404 says nothing of an issue gone there.
            search_failed: bool = false,
            /// Catalog milestones' names by ID: an issue linked to one has
            /// its name now, renamed or not; one paired there, the title
            /// it has there (`v2 (2)` for a second `v2`, milestones.zig).
            milestone_names: std.StringHashMapUnmanaged([]const u8) = .empty,
            budget: *ic.WriteBudget,
            store: *Store,
            /// The latest forge time a write reported: the next cursor.
            seen: i64 = 0,

            fn saw(ctx: *Run, t: ?ic.Time) void {
                if (t) |x| ctx.seen = @max(ctx.seen, x.seconds);
            }

            fn write(ctx: *Run) Error!void {
                if (ctx.options.cancel) |c| if (c.load(.acquire)) return error.Canceled;
                try ic.WriteBudget.before(F, ctx.budget);
            }

            fn checkpoint(ctx: *Run, snap: state_mod.Issue) Error!void {
                try ctx.state.put(ctx.arena, snap);
                try ctx.save();
            }

            fn save(ctx: *Run) Error!void {
                if (ctx.options.dry_run) return;
                const who = try ctx.self.repo.identity(ctx.arena, null);
                try ctx.store.save(ctx.arena, &ctx.state, who, "Checkpoint forge write\n");
            }

            fn milestoneOf(ctx: *const Run, issue: HubIssue) ?[]const u8 {
                if (issue.milestone_id) |id| if (ctx.milestone_names.get(id)) |n| return n;
                return issue.milestone;
            }

            /// The issue's number on this forge.
            fn numberOf(ctx: *const Run, issue: HubIssue) ?u64 {
                for (issue.provider_ids) |pid| if (ctx.r.numberOf(pid)) |n| {
                    // Transferred away: not this issue's any more.
                    if (!ctx.state.isGone(n)) return n;
                };
                if (ctx.options.would_link) |w| return w.get(issue.id);
                return null;
            }

            /// The account the forge says wrote what this run made: the
            /// token's, remembered (an earlier one stays trusted).
            fn learn(ctx: *Run, author: ?ic.User) Error!void {
                const a = author orelse return;
                if (a.login.len == 0) return;
                ctx.verified_account = true;
                if (a.sameAccount(ctx.account) and a.id == ctx.account.id) return;
                ctx.account = a;
                try ctx.state.setAccount(ctx.arena, a);
            }

            /// Recover marked issues after a lost response, including creates made
            /// by an earlier account. Lookup once per account since the oldest intent.
            fn madeBefore(ctx: *Run) Error!std.StringHashMapUnmanaged(ic.Issue) {
                var found: std.StringHashMapUnmanaged(ic.Issue) = .empty;
                var since = ctx.state.cursor;
                for (ctx.state.pending.items) |p| since = @min(since, p.since);
                var searched: std.StringHashMapUnmanaged(void) = .empty;
                try ctx.findMarked(&found, &searched, ctx.account, since);
                for (ctx.state.pending.items) |p| {
                    // A token that couldn't say its account: the state's.
                    const author = p.account orelse ctx.state.account orelse continue;
                    try ctx.findMarked(&found, &searched, author, since);
                }
                return found;
            }

            fn findMarked(
                ctx: *Run,
                found: *std.StringHashMapUnmanaged(ic.Issue),
                searched: *std.StringHashMapUnmanaged(void),
                author: ic.User,
                since: i64,
            ) Error!void {
                if (author.login.len == 0) return;
                const key = try std.ascii.allocLowerString(ctx.arena, author.login);
                if ((try searched.getOrPut(ctx.arena, key)).found_existing) return;
                const made = try ctx.self.forge.createdBy(ctx.arena, author.login, .{
                    .seconds = since - 600,
                });
                for (made) |m| {
                    if (m.pull_request or !ctx.state.trusts(m.author)) continue;
                    try rememberMade(ctx, found, m);
                }
            }

            fn rememberMade(
                ctx: *Run,
                found: *std.StringHashMapUnmanaged(ic.Issue),
                m: ic.Issue,
            ) !void {
                const mk = text.strip(m.body).marker orelse return;
                if (mk == .issue and !found.contains(mk.issue)) {
                    try found.put(ctx.arena, mk.issue, m);
                }
            }

            /// `madeBefore`, read when an issue with no copy there first
            /// needs it: a run that makes none asks the forge nothing.
            fn madeBeforeOnce(ctx: *Run) Error!std.StringHashMapUnmanaged(ic.Issue) {
                if (ctx.made_before) |m| return m;
                if (ctx.made_before_failed == null) {
                    if (ctx.madeBefore()) |m| {
                        ctx.made_before = m;
                        return m;
                    } else |err| {
                        if (err == error.OutOfMemory) return err;
                        ctx.made_before_failed = .{ .err = err, .problem = try std.fmt.allocPrint(
                            ctx.arena,
                            "searching for copies made before: {s}",
                            .{ctx.self.forge.problem()},
                        ) };
                    }
                }
                const failed = ctx.made_before_failed.?;
                ctx.note = failed.problem;
                ctx.search_failed = true;
                return failed.err;
            }

            fn exportIssue(ctx: *Run, issue: HubIssue) Error!?Done {
                if (issue.has_local_only) return null;
                const number = ctx.numberOf(issue) orelse {
                    if (issue.deleted) return null;
                    const made = try ctx.madeBeforeOnce();
                    if (made.get(issue.id)) |m| return try ctx.adopt(issue, m);
                    if (ctx.state.pendingFor(issue.id)) |p| {
                        // A create whose response was lost. `madeBefore`
                        // searched its account's issues for the marker: not
                        // found there, it never got there, and it's made now.
                        // With no account to search, or one the state doesn't
                        // trust (whose marked issues the search skips), there's
                        // no telling: held.
                        const author = p.account orelse ctx.state.account orelse
                            return ctx.heldCreate();
                        const ours = ctx.verified_account and ctx.account.sameAccount(author);
                        if (!ours and !ctx.state.trusts(author)) return ctx.heldCreate();
                    }
                    // Maybe already there: waits for `mirror link`.
                    if (ctx.state.proposed(issue.id)) return Done.of(issue, null, .skipped);
                    // Upstream's rule: skip what was imported from another
                    // provider. Exported to one isn't imported from it.
                    if (!ctx.options.cross_platform and issue.origin_provider_id != null)
                        return Done.of(issue, null, .skipped);
                    return try ctx.create(issue);
                };
                ctx.state.dropPending(issue.id);
                if (issue.deleted) return try ctx.remove(issue, number);
                return try ctx.update(issue, number);
            }

            // --- What the forge should show.

            /// The issue came from this forge: its text there is its author's,
            /// left without marker or header.
            fn isFromHere(ctx: *const Run, issue: HubIssue) bool {
                const origin = issue.origin_provider_id orelse return false;
                return ctx.r.numberOf(origin) != null;
            }

            /// `#n` from this repository's numbers to this forge's.
            fn refsOut(ctx: *Run, t: []const u8) Allocator.Error![]const u8 {
                const numbers: refs.Map = .{ .context = ctx, .call = refTarget };
                const out = try refs.rewriteAll(ctx.arena, t, numbers, ctx.options.mentions);
                const im = ctx.options.images orelse return out;
                return images_mod.rewriteOut(ctx.arena, out, im);
            }

            fn refTarget(
                context: ?*const anyopaque,
                arena: Allocator,
                n: u64,
            ) Allocator.Error!?refs.Target {
                const ctx: *const Run = @ptrCast(@alignCast(context.?));
                // `#n` here is the default mirror's number (forge IDs).
                const p = ctx.options.default_mirror orelse return null;
                const k = ctx.by_default_number.get(n) orelse {
                    if (ctx.r.eql(p)) return null;
                    return .{ .text = try issueUrl(arena, p, n) };
                };
                const issue = ctx.issues[k];
                if (ctx.numberOf(issue)) |m| return .{ .number = m };
                return .{ .text = try issueUrl(arena, p, n) };
            }

            fn desiredLabels(ctx: *Run, issue: HubIssue) Allocator.Error![]const []const u8 {
                const map = ctx.options.labels orelse return issue.labels;
                const a = ctx.arena;
                return labels_mod.join(a, issue.labels, issue.priority, issue.workflow, map);
            }

            /// Labels there the hub can't take (a comma), or had no room for
            /// (`left_labels`, kept up to date): an edit of the labels, which
            /// sets them all, leaves them there.
            fn leftThere(
                ctx: *Run,
                snap: *state_mod.Issue,
                hub: []const []const u8,
            ) Allocator.Error![]const []const u8 {
                const a = ctx.arena;
                const there = if (ctx.options.labels) |map|
                    (try labels_mod.split(a, snap.labels, map)).plain
                else
                    snap.labels;
                var out: std.ArrayList([]const u8) = .empty;
                var no_room: std.ArrayList([]const u8) = .empty;
                for (there) |l| {
                    const is_here = if (ctx.r.forge == .github)
                        within(&.{l}, hub)
                    else
                        contains(hub, l);
                    if (is_here) continue;
                    if (contains(snap.left_labels, l)) {
                        try no_room.append(a, l);
                    } else if (labels_fmt.validate(l)) |_| continue else |_| {}
                    try out.append(a, l);
                }
                snap.left_labels = no_room.items;
                return out.items;
            }

            /// `own`: the copy there is its author's post (sent as them),
            /// which stays without a header.
            /// Sets `cut`: whether the text was cut for GitHub's limit.
            fn desiredBody(ctx: *Run, issue: HubIssue, own: bool) Allocator.Error![]const u8 {
                return ctx.fit(issue, try ctx.bodyText(issue, own), github_body_chars, .chars);
            }

            fn desiredComment(ctx: *Run, issue: HubIssue, c: Comment) Allocator.Error![]const u8 {
                return ctx.fit(issue, try ctx.commentText(issue, c), github_comment_bytes, .bytes);
            }

            /// Text over GitHub's limit, cut there with a note; the whole
            /// is here. Others take the hub's 1 MiB.
            fn fit(
                ctx: *Run,
                issue: HubIssue,
                t: []const u8,
                max: usize,
                unit: enum { chars, bytes },
            ) Allocator.Error![]const u8 {
                ctx.cut = false;
                if (ctx.r.forge != .github) return t;
                const total = if (unit == .bytes) t.len else codepoints(t);
                if (total <= max) return t;
                ctx.cut = true;
                const note = try std.fmt.allocPrint(
                    ctx.arena,
                    "\n\n{s} at {d} of {d} {s}; the whole text: `git issue show {s}`._\n",
                    .{ cut_note, max - 512, total, @tagName(unit), shortId(issue.id) },
                );
                const keep = max - 512;
                const end = if (unit == .bytes) boundary(t, keep) else byteOf(t, keep);
                return std.mem.concat(ctx.arena, u8, &.{ t[0..end], note });
            }

            /// The state and reason to send: `duplicate` is not planned
            /// where the forge refused it.
            fn stateOf(ctx: *const Run, issue: HubIssue) struct { ic.State, ?ic.StateReason } {
                const st, const reason = desiredState(ctx.self.repo, ctx.r.forge, issue);
                if (reason == .duplicate and ctx.state.no_duplicate) return .{ st, .not_planned };
                return .{ st, reason };
            }

            /// What of an issue failed, while its other parts go on.
            const Failed = struct {
                err: ?Error = null,
                /// The forge's words for `err`.
                words: []const u8 = "",
                waits: bool = false,
            };

            const Again = struct {
                number: u64,
                patch: *ic.IssuePatch,
                err: Error,
                /// The assignees it has and still should.
                kept: []const []const u8,
                missing: []const []const u8,
                assignees: []const []const u8,
                d: *Done,
                failed: *Failed,
                reason: *?ic.StateReason,
            };

            /// An edit the forge refused, sent again without what it won't
            /// take, each once: `duplicate` on a GitHub without it (not
            /// planned, from now on), a close Forgejo holds for open
            /// dependencies (412; the rest goes), an assignee (the others
            /// go). Null: it failed, in `failed`; `patch` is what was sent.
            fn editAgain(ctx: *Run, a: Again) Error!?ic.Made {
                const gh = ctx.r.forge == .github;
                var err = a.err;
                var tried_duplicate = false;
                var tried_close = false;
                for (0..3) |_| {
                    if (err == error.Rejected and gh and a.patch.state_reason == .duplicate and
                        !tried_duplicate)
                    {
                        tried_duplicate = true;
                        var again = a.patch.*;
                        again.state_reason = .not_planned;
                        try ctx.write();
                        if (ctx.self.forge.editIssue(ctx.arena, a.number, again)) |m| {
                            ctx.state.no_duplicate = true;
                            a.patch.* = again;
                            a.reason.* = .not_planned;
                            return m;
                        } else |e| if (e != error.Rejected) {
                            try ctx.keepGoing(e, a.failed);
                            return null;
                        }
                        // Refused for something else: the others.
                        continue;
                    }
                    const closing = a.patch.state == .closed;
                    if (err == error.Rejected and !gh and closing and !tried_close) {
                        tried_close = true;
                        var again = a.patch.*;
                        again.state = null;
                        again.state_reason = null;
                        try ctx.keepGoing(err, a.failed);
                        a.failed.waits = true;
                        a.patch.* = again;
                        if (again.isEmpty()) return null;
                        try ctx.write();
                        const sent = ctx.self.forge.editIssue(ctx.arena, a.number, again);
                        if (sent) |m| return m else |e| err = e;
                        continue;
                    }
                    // Forgejo answers an assignee it can't take with 500.
                    const refused = err == error.Rejected or (err == error.BadResponse and !gh);
                    if (refused and a.patch.assignees != null) {
                        var again = a.patch.*;
                        again.assignees = a.kept;
                        const left = try without(ctx.arena, a.assignees, a.kept);
                        a.d.unassigned = try both(ctx.arena, a.missing, left);
                        try ctx.write();
                        const sent = ctx.self.forge.editIssue(ctx.arena, a.number, again);
                        if (sent) |m| return m else |e| {
                            // Both refused, the reason and an assignee: both off.
                            const both_refused = e == error.Rejected and tried_duplicate and
                                again.state_reason == .duplicate;
                            if (!both_refused) {
                                try ctx.keepGoing(e, a.failed);
                                return null;
                            }
                            again.state_reason = .not_planned;
                            try ctx.write();
                            const retried = ctx.self.forge.editIssue(ctx.arena, a.number, again);
                            const m = retried catch |e2| {
                                try ctx.keepGoing(e2, a.failed);
                                return null;
                            };
                            ctx.state.no_duplicate = true;
                            a.patch.state_reason = .not_planned;
                            a.reason.* = .not_planned;
                            return m;
                        }
                    }
                    break;
                }
                try ctx.keepGoing(err, a.failed);
                return null;
            }

            /// Forgejo won't close an issue with open dependencies (412): on
            /// Forgejo its blockers and its children, those there.
            fn holdsClose(ctx: *Run, issue: HubIssue) Allocator.Error!bool {
                if (ctx.r.forge == .github) return false;
                if (ctx.held_closes == null) {
                    // Once a run: issues with an open blocker or child there.
                    var open: std.StringHashMapUnmanaged(void) = .empty;
                    for (ctx.issues) |o| {
                        const there = ctx.numberOf(o) != null;
                        if (o.deleted or ctx.self.repo.isDone(o) or !there) continue;
                        try open.put(ctx.arena, o.id, {});
                    }
                    var held: std.StringHashMapUnmanaged(void) = .empty;
                    for (ctx.issues) |o| {
                        if (o.parent) |p| if (open.contains(o.id)) try held.put(ctx.arena, p, {});
                        for (o.blocked_by) |x| {
                            if (open.contains(x)) try held.put(ctx.arena, o.id, {});
                        }
                    }
                    ctx.held_closes = held;
                }
                return ctx.held_closes.?.contains(issue.id);
            }

            /// The dependencies issue `number` has there, taken off: it is
            /// deleted here. One that won't go stays, and the close waits.
            fn dropDependencies(ctx: *Run, number: u64) Error!void {
                const forge = ctx.self.forge;
                // What ends the run (the network, a limit) ends it here too;
                // one that won't go is left, and the close waits.
                const deps = forge.blockedBy(ctx.arena, number) catch |err| {
                    if (err == error.OutOfMemory or stops(err)) return err;
                    return;
                };
                for (deps) |other| {
                    try ctx.write();
                    forge.link(ctx.arena, .{
                        .kind = .blocked_by,
                        .number = number,
                        .other = other,
                    }, false) catch |err| if (err == error.OutOfMemory or stops(err)) return err;
                }
            }

            /// A close held there (`holdsClose`): the issue's failure,
            /// refused, after the rest went.
            fn heldClose(held: bool, failed: *Failed) void {
                if (!held or failed.err != null) return;
                failed.err = error.Rejected;
                failed.words = "closed here, held there until its dependencies are closed";
            }

            /// A create whose answer was lost, by an account this run can't
            /// tell: held, and the push stops (not the forge's 403).
            fn heldCreate(ctx: *Run) Error {
                ctx.note = "a create whose answer was lost, by an account " ++
                    "this run can't tell: held";
                ctx.held_create = true;
                return error.Forbidden;
            }

            /// GitHub refused `duplicate` (an older Enterprise Server?).
            fn dupRefused(ctx: *const Run, err: anyerror, reason: ?ic.StateReason) bool {
                return err == error.Rejected and reason == .duplicate and ctx.r.forge == .github;
            }

            fn bodyText(ctx: *Run, issue: HubIssue, own: bool) Allocator.Error![]const u8 {
                if (ctx.isFromHere(issue)) return ownRefs(ctx.arena, ctx.r, try ctx.refsOut(
                    issue.description,
                ));
                const description = try ctx.refsOut(issue.description);
                if (own) return text.sentIssue(ctx.arena, issue.id, description);
                var links: std.ArrayList(text.Link) = .empty;
                for (issue.provider_ids) |pid| {
                    if (ctx.r.numberOf(pid) != null) continue;
                    if (try ctx.linkOf(pid)) |l| try links.append(ctx.arena, l);
                }
                const origin = if (issue.origin_provider_id) |pid| try ctx.linkOf(pid) else null;
                return text.issueBody(ctx.arena, .{
                    .uuid = issue.id,
                    .author = issue.author.name,
                    .origin = origin,
                    .body = description,
                    .links = links.items,
                });
            }

            /// The repository a `Provider-ID` is of: in a mirror run, the
            /// mirror whose IDs it matches, else none (an old record of a
            /// copy since linked again gets no link); in an export, what it
            /// says.
            fn repositoryFor(ctx: *const Run, pid: []const u8) ?ic.Repository {
                if (ctx.options.repositories.len == 0) return repositoryOf(pid);
                for (ctx.options.repositories) |m| {
                    if (m.numberOf(pid) != null or m.commentNumber(pid) != null) return m;
                }
                return null;
            }

            /// `[GitHub #12](…)` of an issue's `Provider-ID`.
            fn linkOf(ctx: *Run, pid: []const u8) Allocator.Error!?text.Link {
                const o = ctx.repositoryFor(pid) orelse return null;
                const n = o.numberOf(pid) orelse return null;
                const url = try issueUrl(ctx.arena, o, n);
                return .{ .forge = o.siteName(), .number = n, .url = url };
            }

            /// Logins for the assignees, and the emails without one. A login
            /// ignores case: one in `there` is as the forge writes it.
            fn desiredAssignees(
                ctx: *Run,
                issue: HubIssue,
                there: []const []const u8,
            ) Allocator.Error!struct {
                []const []const u8,
                []const []const u8,
            } {
                var logins: std.ArrayList([]const u8) = .empty;
                var missing: std.ArrayList([]const u8) = .empty;
                for (issue.assignees) |a| {
                    const given = if (ctx.options.logins) |l| l.call(l.context, a.email) else null;
                    const login = given orelse noreplyLogin(ctx.r, a.email);
                    const x = login orelse {
                        try missing.append(ctx.arena, a.email);
                        continue;
                    };
                    // One person behind two addresses: one login.
                    for (logins.items) |y| {
                        if (std.ascii.eqlIgnoreCase(x, y)) break;
                    } else try logins.append(ctx.arena, for (there) |y| {
                        if (std.ascii.eqlIgnoreCase(x, y)) break y;
                    } else x);
                }
                return .{ logins.items, missing.items };
            }

            const Comment = issue_model.Comment;

            fn isText(c: Comment) bool {
                return c.kind == .comment and !c.is_merge;
            }

            /// The comment came from this forge: its text there is its author's.
            fn commentFromHere(ctx: *const Run, c: Comment) ?u64 {
                const cid = c.provider_comment_id orelse return null;
                if (c.exported_commit != null) return null;
                return commentNumber(ctx.r, cid);
            }

            fn commentText(ctx: *Run, issue: HubIssue, c: Comment) Allocator.Error![]const u8 {
                const t = try ctx.refsOut(try c.currentText(ctx.arena));
                if (ctx.commentFromHere(c) != null) return ownRefs(ctx.arena, ctx.r, t);
                const hex = c.oid.hex();
                const origin: ?text.Origin = if (c.provider_comment_id) |cid| blk: {
                    if (c.exported_commit != null) break :blk null;
                    const o = ctx.repositoryFor(cid) orelse break :blk null;
                    const url = try commentUrl(ctx.arena, o, issue, cid);
                    break :blk .{ .forge = o.siteName(), .url = url };
                } else null;
                return text.commentBody(ctx.arena, .{
                    .oid = try ctx.arena.dupe(u8, hex.slice()),
                    .author = c.author.name,
                    .origin = origin,
                    .text = t,
                });
            }

            /// The forge's comment ID of each hub comment on this forge: its own
            /// if it came from here, else an export record's.
            fn commentLinks(
                ctx: *Run,
                issue: HubIssue,
            ) Allocator.Error!std.StringHashMapUnmanaged(u64) {
                var links: std.StringHashMapUnmanaged(u64) = .empty;
                for (issue.comments) |c| {
                    if (c.exported_commit) |target| {
                        const cid = c.provider_comment_id orelse continue;
                        const id = commentNumber(ctx.r, cid) orelse continue;
                        try links.put(ctx.arena, target, id);
                    } else if (ctx.commentFromHere(c)) |id| {
                        const hex = c.oid.hex();
                        try links.put(ctx.arena, try ctx.arena.dupe(u8, hex.slice()), id);
                    }
                }
                return links;
            }

            // --- Writes.

            fn create(ctx: *Run, issue: HubIssue) Error!Done {
                const assignees, const missing = try ctx.desiredAssignees(issue, &.{});
                const body = try ctx.desiredBody(issue, false);
                const body_cut = ctx.cut;
                var d = Done.of(issue, null, .created);
                d.unassigned = missing;
                if (ctx.options.dry_run) {
                    for (issue.comments) |c| if (isText(c) and !c.deleted and !c.purged) {
                        d.comments_posted += 1;
                    };
                    return d;
                }
                try ctx.write();
                if (ctx.state.pendingFor(issue.id) == null) {
                    const now = (try ctx.self.repo.identity(ctx.arena, null)).committer.time;
                    try ctx.state.addPending(ctx.arena, .{
                        .uuid = issue.id,
                        .since = now,
                        // Unverified (a token limited to the repository): the
                        // account the state learned, whose issues the next
                        // run searches for this one's marker.
                        .account = if (ctx.verified_account) ctx.account else ctx.state.account,
                    });
                    try ctx.save();
                }
                const new: ic.NewIssue = .{
                    .title = issue.title,
                    .body = body,
                    .labels = try oneCase(ctx.arena, ctx.r.forge, try ctx.desiredLabels(issue)),
                    .assignees = assignees,
                    .milestone = ctx.milestoneOf(issue),
                };
                const made = ctx.self.forge.createIssue(ctx.arena, new) catch |err| switch (err) {
                    error.Rejected => if (assignees.len > 0) blk: {
                        // An assignee it won't take: without them.
                        var again = new;
                        again.assignees = &.{};
                        d.unassigned = try both(ctx.arena, missing, assignees);
                        try ctx.write();
                        break :blk try ctx.self.forge.createIssue(ctx.arena, again);
                    } else return err,
                    else => return err,
                };
                d.number = made.number;
                ctx.saw(made.updated);
                try ctx.learn(made.author);
                try ctx.recordIssue(issue, made.number);
                ctx.state.dropPending(issue.id);
                var snap: state_mod.Issue = .{
                    .uuid = issue.id,
                    .number = made.number,
                    .id = made.id,
                    .title = fingerprint(issue.title),
                    .body = content(body),
                    .header = fingerprint(text.headerOf(body)),
                    .labels = new.labels,
                    .assignees = if (d.unassigned.len > missing.len) &.{} else assignees,
                    .refused = if (d.unassigned.len > missing.len) assignees else &.{},
                    .milestone = ctx.milestoneOf(issue),
                };
                if (made.observed) |observed| {
                    const refused = snap.refused;
                    snap = try ctx.snapshotOf(issue.id, observed);
                    snap.refused = refused;
                }
                snap.cut = body_cut;
                try ctx.checkpoint(snap);
                // Each part fails alone: the issue's next run sends it again.
                var failed: Failed = .{};
                const st, var reason = ctx.stateOf(issue);
                const held = st == .closed and (try ctx.holdsClose(issue));
                if (st == .closed and !held) close: {
                    try ctx.write();
                    const sent = ctx.self.forge.editIssue(ctx.arena, made.number, .{
                        .state = .closed,
                        .state_reason = reason,
                    });
                    const e = sent catch |err| retry: {
                        if (!ctx.dupRefused(err, reason)) {
                            try ctx.keepGoing(err, &failed);
                            // Forgejo's 412: a dependency made there.
                            failed.waits = err == error.Rejected and ctx.r.forge != .github;
                            break :close;
                        }
                        try ctx.write();
                        const m = ctx.self.forge.editIssue(ctx.arena, made.number, .{
                            .state = .closed,
                            .state_reason = .not_planned,
                        }) catch |again| {
                            // Refused for something else: the first answer.
                            const e = if (again == error.Rejected) err else again;
                            try ctx.keepGoing(e, &failed);
                            break :close;
                        };
                        // A GitHub without `duplicate`: not planned, from now on.
                        ctx.state.no_duplicate = true;
                        reason = .not_planned;
                        break :retry m;
                    };
                    ctx.saw(e.updated);
                    snap.state = if (e.observed) |observed| observed.state else .closed;
                    snap.reason = if (e.observed) |observed| observed.state_reason else reason;
                    try ctx.checkpoint(snap);
                }
                if (issue.locked) {
                    try ctx.write();
                    if (ctx.self.forge.lock(ctx.arena, made.number, true, issue.lock_reason)) {
                        snap.locked = true;
                    } else |err| try ctx.keepGoing(err, &failed);
                }
                try ctx.checkpoint(snap);
                ctx.syncComments(issue, made.number, &d, false, &failed) catch |err| {
                    try ctx.keepGoing(err, &failed);
                };
                heldClose(held, &failed);
                try ctx.report(failed);
                return d;
            }

            /// An issue a stopped run made: recorded now.
            fn adopt(ctx: *Run, issue: HubIssue, m: ic.Issue) Error!Done {
                if (!ctx.options.dry_run) try ctx.recordIssue(issue, m.number);
                ctx.state.dropPending(issue.id);
                ctx.saw(m.updated);
                var d = try ctx.update(issue, m.number);
                d.repaired += 1;
                d.action = .created;
                return d;
            }

            fn recordIssue(ctx: *Run, issue: HubIssue, number: u64) Error!void {
                try recordIssueLink(ctx.self.repo, ctx.arena, issue.id, ctx.r, number);
            }

            /// What the forge shows, as a snapshot: for a mirror without one.
            fn snapshotOf(
                ctx: *Run,
                uuid: []const u8,
                m: ic.Issue,
            ) Allocator.Error!state_mod.Issue {
                var s: state_mod.Issue = .{
                    .uuid = uuid,
                    .number = m.number,
                    .title = undefined,
                    .body = undefined,
                };
                try observe(ctx.arena, &s, m);
                return s;
            }

            fn update(ctx: *Run, issue: HubIssue, number: u64) Error!Done {
                var snap: state_mod.Issue = if (ctx.state.find(issue.id)) |s| s.* else blk: {
                    // No snapshot: what the forge shows now.
                    const m = ctx.self.forge.issue(ctx.arena, number) catch |err| switch (err) {
                        error.NotFound => return Done.of(issue, number, .skipped),
                        else => return err,
                    };
                    var s = try ctx.snapshotOf(issue.id, m);
                    // Its comments, by the links in the history.
                    const remote = try ctx.self.forge.comments(ctx.arena, number);
                    var cs: std.ArrayList(state_mod.Comment) = .empty;
                    var links = try ctx.commentLinks(issue);
                    var it = links.iterator();
                    while (it.next()) |e| for (remote) |rc| if (rc.id == e.value_ptr.*) {
                        try cs.append(ctx.arena, .{
                            .oid = e.key_ptr.*,
                            .id = rc.id,
                            .body = content(rc.body),
                            .header = fingerprint(text.headerOf(rc.body)),
                        });
                    };
                    s.comments = cs.items;
                    break :blk s;
                };
                const tried = try both(ctx.arena, snap.assignees, snap.refused);
                const assignees, const missing = try ctx.desiredAssignees(issue, tried);
                // Seen without a header: posted by its author, not copied.
                const own = if (snap.header) |h| std.mem.eql(u8, &h, &fingerprint("")) else false;
                const body = try ctx.desiredBody(issue, own);
                const body_cut = ctx.cut;
                const st, var reason = ctx.stateOf(issue);
                var patch: ic.IssuePatch = .{};
                var fields: std.ArrayList([]const u8) = .empty;
                if (!std.mem.eql(u8, &snap.title, &fingerprint(issue.title))) {
                    patch.title = issue.title;
                    try fields.append(ctx.arena, "title");
                }
                const header = fingerprint(text.headerOf(body));
                const header_moved = !ctx.isFromHere(issue) and
                    !std.mem.eql(u8, &(snap.header orelse fingerprint("")), &header);
                // From here, its text as the author wrote it counts too:
                // a `#n` there that came in as a URL (`ownRefs`).
                const same_body = std.mem.eql(u8, &snap.body, &content(body)) or
                    (ctx.isFromHere(issue) and std.mem.eql(
                        u8,
                        &snap.body,
                        &content(try ctx.refsOut(issue.description)),
                    ));
                if (!same_body or header_moved) {
                    patch.body = body;
                    try fields.append(ctx.arena, "body");
                }
                const reason_changed = st == .closed and snap.reason != reason and reason != null;
                // Forgejo won't close it yet: no request until it would.
                const held = st == .closed and snap.state != .closed and
                    try ctx.holdsClose(issue);
                if (!held and (snap.state != st or reason_changed)) {
                    patch.state = st;
                    patch.state_reason = reason;
                    try fields.append(ctx.arena, "state");
                }
                const hub_labels = try ctx.desiredLabels(issue);
                const left = try ctx.leftThere(&snap, hub_labels);
                const parts = [_][]const []const u8{ hub_labels, left };
                const all_labels = try std.mem.concat(ctx.arena, []const u8, &parts);
                const want_labels = try oneCase(ctx.arena, ctx.r.forge, all_labels);
                // GitHub's label names ignore case: its `bug` is our `Bug`.
                if (!sameLabels(ctx.r.forge, snap.labels, want_labels)) {
                    patch.labels = want_labels;
                    try fields.append(ctx.arena, "labels");
                }
                if (!sameSet(tried, assignees)) {
                    patch.assignees = assignees;
                    try fields.append(ctx.arena, "assignees");
                }
                const ms = ctx.milestoneOf(issue) orelse "";
                if (!std.mem.eql(u8, snap.milestone orelse "", ms)) {
                    patch.milestone = ms;
                    try fields.append(ctx.arena, "milestone");
                }
                var d = Done.of(issue, number, .updated);
                d.fields = fields.items;
                d.unassigned = missing;
                // Refused, the assignees it has and still should: the
                // others go, and the refused aren't tried again.
                const kept = try common(ctx.arena, snap.assignees, assignees);
                // Each part fails alone: the issue's next run sends it again.
                var failed: Failed = .{};
                if (!patch.isEmpty() and !ctx.options.dry_run) edit: {
                    try ctx.write();
                    const forge = ctx.self.forge;
                    const answer = forge.editIssue(ctx.arena, number, patch);
                    const edited = answer catch |err| (try ctx.editAgain(.{
                        .number = number,
                        .patch = &patch,
                        .err = err,
                        .kept = kept,
                        .missing = missing,
                        .assignees = assignees,
                        .d = &d,
                        .failed = &failed,
                        .reason = &reason,
                    })) orelse break :edit;
                    // What the forge says it shows now, else what was sent.
                    const actual: ?state_mod.Issue = if (edited.observed) |observed|
                        try ctx.snapshotOf(issue.id, observed)
                    else
                        null;
                    if (patch.title != null)
                        snap.title = if (actual) |a| a.title else fingerprint(issue.title);
                    if (patch.body != null) {
                        snap.body = if (actual) |a| a.body else content(body);
                        snap.header = if (actual) |a| a.header else header;
                        snap.cut = body_cut;
                    }
                    if (patch.state != null) {
                        snap.state = if (actual) |a| a.state else st;
                        snap.reason = if (actual) |a| a.reason else reason;
                    }
                    if (patch.labels) |l| snap.labels = if (actual) |a| a.labels else l;
                    if (patch.assignees != null) {
                        const refused = d.unassigned.len > missing.len;
                        const sent = if (refused) kept else assignees;
                        snap.assignees = if (actual) |a| a.assignees else sent;
                        snap.refused = if (refused)
                            try without(ctx.arena, assignees, kept)
                        else
                            &.{};
                    }
                    if (patch.milestone != null)
                        snap.milestone = if (actual) |a| a.milestone else ctx.milestoneOf(issue);
                    ctx.saw(edited.updated);
                    try ctx.checkpoint(snap);
                }
                // The copy is the text sent, now or before (a state lost, or
                // an old version's): cut as that text is.
                if (std.mem.eql(u8, &snap.body, &content(body))) snap.cut = body_cut;
                // Locked or unlocked here: there too, before the comments
                // (a lock holds new ones back).
                if (issue.locked != snap.locked) {
                    var with: std.ArrayList([]const u8) = .empty;
                    try with.appendSlice(ctx.arena, d.fields);
                    try with.append(ctx.arena, "lock");
                    d.fields = with.items;
                    if (!ctx.options.dry_run) {
                        try ctx.write();
                        const forge = ctx.self.forge;
                        if (forge.lock(ctx.arena, number, issue.locked, issue.lock_reason)) {
                            snap.locked = issue.locked;
                        } else |err| try ctx.keepGoing(err, &failed);
                    }
                }
                try ctx.state.put(ctx.arena, snap);
                ctx.syncComments(issue, number, &d, true, &failed) catch |err|
                    try ctx.keepGoing(err, &failed);
                heldClose(held, &failed);
                try ctx.report(failed);
                if (d.fields.len == 0 and d.comments_posted == 0 and d.comments_edited == 0 and
                    d.comments_deleted == 0 and d.repaired == 0) d.action = .unchanged;
                return d;
            }

            /// Posts, edits and deletes comments until the forge has the hub's.
            fn syncComments(
                ctx: *Run,
                issue: HubIssue,
                number: u64,
                d: *Done,
                known: bool,
                failed: *Failed,
            ) Error!void {
                const forge = ctx.self.forge;
                var links = try ctx.commentLinks(issue);
                const snap_ptr = ctx.state.find(issue.id).?;
                var snap = snap_ptr.*;
                var kept: std.ArrayList(state_mod.Comment) = .empty;
                try kept.appendSlice(ctx.arena, snap.comments);
                // Comments cut for GitHub's limit, as their copies are.
                var cuts: std.ArrayList([]const u8) = .empty;
                try cuts.appendSlice(ctx.arena, snap.cut_comments);
                // What a stopped run posted, including its observed body.
                var posted: ?std.StringHashMapUnmanaged(ic.Comment) = null;
                // An edit or delete fails alone; a new comment refused for
                // good (too long) too, but any other failure stops the
                // new ones: they go in order.
                for (issue.comments) |c| {
                    if (!isText(c)) continue;
                    const hex = c.oid.hex();
                    const oid = try ctx.arena.dupe(u8, hex.slice());
                    const linked = links.get(oid);
                    if (c.deleted or c.purged) {
                        const id = linked orelse continue;
                        if (!ctx.options.deletions) continue;
                        // Hidden there by a moderator: it stays, hidden.
                        if (ctx.state.isHidden(id)) continue;
                        // Not there (any more): nothing to delete.
                        if (findKept(kept.items, oid) == null) continue;
                        d.comments_deleted += 1;
                        if (ctx.options.dry_run) continue;
                        try ctx.write();
                        forge.deleteComment(ctx.arena, number, id) catch |err| switch (err) {
                            error.NotFound => {},
                            else => {
                                try ctx.keepGoing(err, failed);
                                continue;
                            },
                        };
                        removeKept(&kept, oid);
                        snap.comments = kept.items;
                        try setCut(ctx.arena, &cuts, oid, false);
                        snap.cut_comments = cuts.items;
                        try ctx.checkpoint(snap);
                        continue;
                    }
                    const want = try ctx.desiredComment(issue, c);
                    const want_cut = ctx.cut;
                    // The copy is that text already (a state lost, or an old
                    // version's): it is cut as that text is.
                    const was = findKept(kept.items, oid);
                    if (was) |k| if (std.mem.eql(u8, &k.body, &content(want))) {
                        try setCut(ctx.arena, &cuts, oid, want_cut);
                        snap.cut_comments = cuts.items;
                    };
                    if (linked) |id| {
                        const have = findKept(kept.items, oid);
                        const as_written = if (ctx.commentFromHere(c) != null)
                            content(try ctx.refsOut(try c.currentText(ctx.arena)))
                        else
                            content(want);
                        if (have) |h| if (std.mem.eql(u8, &h.body, &content(want)) or
                            std.mem.eql(u8, &h.body, &as_written))
                        {
                            // Its header too: a link that moved (an instance
                            // now known) is rewritten. Not kept yet (an older
                            // state): taken as it is, nothing rewritten blindly.
                            const hw = fingerprint(text.headerOf(want));
                            const hh = h.header orelse {
                                setKept(&kept, oid, id, want);
                                snap.comments = kept.items;
                                continue;
                            };
                            if (std.mem.eql(u8, &hh, &hw)) continue;
                            // Seen without one: its author's own post.
                            if (std.mem.eql(u8, &hh, &fingerprint(""))) continue;
                        };
                        if (have == null) {
                            // Linked, never seen: what is there now is its text.
                            try kept.append(ctx.arena, kept1(oid, id, want));
                            try setCut(ctx.arena, &cuts, oid, want_cut);
                            snap.cut_comments = cuts.items;
                            if (known) continue;
                        }
                        d.comments_edited += 1;
                        if (ctx.options.dry_run) continue;
                        try ctx.write();
                        const edited = forge.editComment(ctx.arena, number, id, want) catch |err|
                            switch (err) {
                                error.NotFound => {
                                    removeKept(&kept, oid);
                                    continue;
                                },
                                else => {
                                    try ctx.keepGoing(err, failed);
                                    continue;
                                },
                            };
                        setKept(&kept, oid, id, edited.body orelse want);
                        snap.comments = kept.items;
                        try setCut(ctx.arena, &cuts, oid, want_cut);
                        snap.cut_comments = cuts.items;
                        try ctx.checkpoint(snap);
                        continue;
                    }
                    // Locked: held until it is unlocked.
                    if (issue.locked) {
                        d.comments_held += 1;
                        continue;
                    }
                    d.comments_posted += 1;
                    if (ctx.options.dry_run) continue;
                    if (posted == null) posted = try ctx.postedByMarker(number);
                    if (posted.?.get(oid)) |rc| {
                        // Posted by a run that stopped before recording it.
                        d.comments_posted -= 1;
                        d.repaired += 1;
                        try ctx.recordComment(issue, number, c.oid, rc.id);
                        try kept.append(ctx.arena, kept1(oid, rc.id, rc.body));
                        snap.comments = kept.items;
                        if (std.mem.eql(u8, &content(rc.body), &content(want))) {
                            try setCut(ctx.arena, &cuts, oid, want_cut);
                            snap.cut_comments = cuts.items;
                        }
                        try ctx.checkpoint(snap);
                        if (!std.mem.eql(u8, &content(rc.body), &content(want))) {
                            try ctx.write();
                            const sent = forge.editComment(ctx.arena, number, rc.id, want);
                            const edited = sent catch |err| {
                                try ctx.keepGoing(err, failed);
                                continue;
                            };
                            setKept(&kept, oid, rc.id, edited.body orelse want);
                            try setCut(ctx.arena, &cuts, oid, want_cut);
                            snap.cut_comments = cuts.items;
                            try ctx.checkpoint(snap);
                            d.comments_edited += 1;
                        }
                        continue;
                    }
                    try ctx.write();
                    const made = ctx.self.forge.createComment(ctx.arena, number, want) catch |err| {
                        if (err != error.Rejected) return err;
                        d.comments_posted -= 1;
                        try ctx.keepGoing(err, failed);
                        continue;
                    };
                    ctx.saw(made.updated);
                    try ctx.learn(made.author);
                    try ctx.recordComment(issue, number, c.oid, made.id);
                    try kept.append(ctx.arena, kept1(oid, made.id, made.body orelse want));
                    snap.comments = kept.items;
                    try setCut(ctx.arena, &cuts, oid, want_cut);
                    snap.cut_comments = cuts.items;
                    try ctx.checkpoint(snap);
                }
                snap.comments = kept.items;
                snap.cut_comments = cuts.items;
                try ctx.state.put(ctx.arena, snap);
            }

            /// A part of an issue failed: the first failure is the issue's,
            /// unless it ends the run. One the forge refused yields to one
            /// it didn't: refused alone says that the rest landed.
            fn keepGoing(ctx: *Run, err: Error, failed: *Failed) Error!void {
                if (err == error.OutOfMemory or stops(err)) return err;
                // Gone there: the next run lists all, whatever else failed.
                if (err == error.NotFound) ctx.state.relistAll();
                if (failed.err) |was|
                    if (was != error.Rejected or err == error.Rejected) return;
                failed.err = err;
                failed.words = try ctx.arena.dupe(u8, ctx.self.forge.problem());
            }

            /// The issue's failure, if a part of it failed.
            fn report(ctx: *Run, failed: Failed) Error!void {
                const err = failed.err orelse return;
                ctx.note = failed.words;
                ctx.waits = failed.waits;
                return err;
            }

            fn postedByMarker(ctx: *Run, number: u64) Error!std.StringHashMapUnmanaged(ic.Comment) {
                var out: std.StringHashMapUnmanaged(ic.Comment) = .empty;
                const remote = ctx.self.forge.comments(ctx.arena, number) catch |err| switch (err) {
                    error.NotFound => return out,
                    else => return err,
                };
                for (remote) |rc| {
                    if (!ctx.state.trusts(rc.author)) continue;
                    const mk = text.strip(rc.body).marker orelse continue;
                    if (mk == .comment) try out.put(ctx.arena, mk.comment, rc);
                }
                return out;
            }

            fn recordComment(
                ctx: *Run,
                issue: HubIssue,
                number: u64,
                oid: Oid,
                id: u64,
            ) Error!void {
                try recordCommentLink(ctx.self.repo, ctx.arena, issue.id, ctx.r, number, oid, id);
            }

            fn remove(ctx: *Run, issue: HubIssue, number: u64) Error!?Done {
                if (!ctx.options.deletions) return null;
                const snap = ctx.state.find(issue.id);
                // Gone there already, or deleted before this mirror knew it.
                if (snap == null) return null;
                var d = Done.of(issue, number, .deleted);
                if (ctx.options.dry_run) return d;
                try ctx.write();
                const forge = ctx.self.forge;
                const gone = forge.deleteIssue(ctx.arena, number) catch |err| switch (err) {
                    error.NotFound => true,
                    // Forgejo and Gitea delete for admins only: closed instead.
                    error.Forbidden => false,
                    else => return err,
                };
                if (!gone) {
                    // The API can't: closed, with a note in place of the body.
                    // Forgejo won't close one with open dependencies (412):
                    // its own go first, as it is gone here (before the close
                    // when the hub says so, else after its 412). One that
                    // won't go: the note alone, and the close waits for the
                    // next run (its snapshot stays).
                    const forgejo = ctx.r.forge != .github;
                    const predicted = forgejo and try ctx.holdsClose(issue);
                    if (predicted) try ctx.dropDependencies(number);
                    var note: ic.IssuePatch = .{
                        .state = .closed,
                        .state_reason = .not_planned,
                        .body = try std.fmt.allocPrint(
                            ctx.arena,
                            "<!-- git-issue:issue={s} -->\n_Deleted._\n",
                            .{issue.id},
                        ),
                    };
                    try ctx.write();
                    var closed = ctx.self.forge.editIssue(ctx.arena, number, note);
                    if (refusedClose(closed) and forgejo and !predicted) {
                        try ctx.dropDependencies(number);
                        try ctx.write();
                        closed = ctx.self.forge.editIssue(ctx.arena, number, note);
                    }
                    if (refusedClose(closed) and forgejo) {
                        note.state = null;
                        note.state_reason = null;
                        try ctx.write();
                        _ = ctx.self.forge.editIssue(ctx.arena, number, note) catch |err| {
                            if (err == error.OutOfMemory or stops(err)) return err;
                        };
                        ctx.note = "deleted here; its close there waits for its dependencies";
                        return error.Rejected;
                    }
                    // Deleted there already (GitHub's admins can): gone.
                    if (closed) |_| {
                        d.fields = &.{"deleted"};
                    } else |err| if (err != error.NotFound) return err;
                }
                ctx.state.remove(issue.id);
                try ctx.save();
                return d;
            }
        };

        pub fn run(self: *Self, arena: Allocator, options: Options) Error!Result {
            const r = self.forge.repository();
            var store = try Store.init(self.repo.backend, self.name);
            var rebuilt = false;
            var state = if (options.preview) |p|
                state_mod.State.parse(arena, try p.serialize(arena)) catch return error.InvalidValue
            else
                (try store.load(arena, &rebuilt)) orelse state_mod.State{};
            const url = try std.fmt.allocPrint(arena, "{f}", .{r});
            if (state.url.len == 0) {
                state = .{ .url = url, .host = r.host };
            } else if (!state.matches(r)) return error.InvalidValue;
            try self.forge.check(arena);
            // A token that can't say which account it is (Forgejo's limited
            // to the repository): the one the state knows, until a write
            // says (`learn`).
            const verified: ?ic.User = self.forge.me(arena) catch |err| switch (err) {
                error.Forbidden => null,
                else => return err,
            };
            const account = verified orelse state.account orelse ic.User{ .login = "" };
            if (verified) |a| try state.setAccount(arena, a);
            var local_budget: ic.WriteBudget = .{ .limit = options.max_writes };
            const budget = options.budget orelse &local_budget;
            const used_before = budget.used;
            if (comptime ic.WriteBudget.countsRequests(F)) self.forge.setWriteBudget(budget);
            defer if (comptime ic.WriteBudget.countsRequests(F)) {
                if (options.budget == null) self.forge.setWriteBudget(null);
            };
            var ctx: Run = .{
                .self = self,
                .arena = arena,
                .options = options,
                .r = r,
                .state = state,
                .account = account,
                .verified_account = verified != null,
                .budget = budget,
                .store = &store,
            };
            var done: std.ArrayList(Done) = .empty;
            var failures: std.ArrayList(Failure) = .empty;
            var result: Result = .{
                .target = self.name,
                .repository = r,
                .done = &.{},
                .failures = &.{},
                .writes = 0,
            };
            result.state_rebuilt = rebuilt;

            const issues = try self.repo.loadAll(arena);
            ctx.issues = issues;
            for (try milestone_mod.Catalog(B).fromRepo(self.repo).list(arena)) |m| {
                const there = if (ctx.state.milestoneOf(m.id)) |s| s.title else m.name;
                try ctx.milestone_names.put(arena, m.id, there);
            }
            std.mem.sort(HubIssue, issues, {}, byCreated);
            if (options.default_mirror) |p| for (issues, 0..) |issue, k| {
                if (issue.deleted) continue;
                for (issue.provider_ids) |pid| if (p.numberOf(pid)) |n| {
                    const e = try ctx.by_default_number.getOrPut(arena, n);
                    if (!e.found_existing) e.value_ptr.* = k;
                };
            };
            var push: ?bool = null;
            // 403s in a row, with no write between.
            var forbidden_row: u32 = 0;
            for (issues, 0..) |issue, n| {
                if (options.progress) |p| p.call(p.context, n, issues.len);
                if (options.only) |only| if (!only.contains(issue.id)) continue;
                if (options.hold) |hold| if (hold.contains(issue.id)) continue;
                const d = ctx.exportIssue(issue) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    // Deleted or transferred there since the last full
                    // listing, which is what sees it: the next run lists all.
                    const searched = ctx.search_failed;
                    ctx.search_failed = false;
                    if (err == error.NotFound and !searched) ctx.state.relistAll();
                    const problem = try arena.dupe(u8, ctx.note orelse self.forge.problem());
                    ctx.note = null;
                    const waits = ctx.waits;
                    ctx.waits = false;
                    const held = ctx.held_create;
                    ctx.held_create = false;
                    // A 403 the account gets everywhere stops the run: a
                    // token without the scope, or three in a row with no
                    // write between. One issue's (its author blocked the
                    // account) is its own, for an account the forge knows
                    // and lets push.
                    if (err == error.Forbidden and !held) forbidden_row += 1;
                    const scope = tokenRefused(problem);
                    // A held create stops it as before, in its own words.
                    const alone = !held and err == error.Forbidden and !scope and
                        forbidden_row < 3 and ctx.verified_account and
                        try mayPush(self.forge, arena, &push);
                    try failures.append(arena, .{
                        .id = issue.id,
                        .number = ctx.numberOf(issue) orelse
                            if (ctx.state.find(issue.id)) |sn| sn.number else null,
                        .err = err,
                        .problem = problem,
                        .refused = err == error.Rejected or alone,
                        .waits = waits,
                    });
                    if (stops(err) and !alone) {
                        result.stopped = err;
                        result.problem = problem;
                        result.not_reached = issues.len - n - 1;
                        break;
                    }
                    continue;
                };
                if (d) |x| {
                    if (x.action != .unchanged and x.action != .skipped) forbidden_row = 0;
                    try done.append(arena, x);
                }
            }
            ctx.state.cursor = @max(ctx.state.cursor, ctx.seen);
            if (!options.dry_run) {
                const who = try self.repo.identity(arena, null);
                const message = try std.fmt.allocPrint(arena, "Export to {f}: {d} writes\n", .{
                    r, budget.used - used_before,
                });
                try store.save(arena, &ctx.state, who, message);
            }
            result.done = done.items;
            result.failures = failures.items;
            result.writes = budget.used - used_before;
            return result;
        }

        /// Whether the account may push there, asked once a run.
        fn mayPush(forge: *F, arena: Allocator, known: *?bool) Allocator.Error!bool {
            if (known.* == null) known.* = (forge.canPush(arena) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            }) orelse false;
            return known.*.?;
        }

        /// What ends the run: the forge or the budget, not one issue.
        fn stops(err: anyerror) bool {
            return switch (err) {
                error.WriteBudget,
                error.RateLimited,
                error.Network,
                error.NotSignedIn,
                error.ToolMissing,
                error.Canceled,
                error.Forbidden,
                => true,
                else => false,
            };
        }
    };
}

fn findKept(list: []const state_mod.Comment, oid: []const u8) ?state_mod.Comment {
    for (list) |c| if (std.mem.eql(u8, c.oid, oid)) return c;
    return null;
}

fn removeKept(list: *std.ArrayList(state_mod.Comment), oid: []const u8) void {
    for (list.items, 0..) |c, n| if (std.mem.eql(u8, c.oid, oid)) {
        _ = list.orderedRemove(n);
        return;
    };
}

/// `oid` in `cuts` or not, as its copy was cut or not.
fn setCut(
    arena: Allocator,
    cuts: *std.ArrayList([]const u8),
    oid: []const u8,
    on: bool,
) Allocator.Error!void {
    for (cuts.items, 0..) |c, k| if (std.mem.eql(u8, c, oid)) {
        if (!on) _ = cuts.orderedRemove(k);
        return;
    };
    if (on) try cuts.append(arena, oid);
}

fn refusedClose(answer: anytype) bool {
    return if (answer) |_| false else |err| err == error.Rejected;
}

fn kept1(oid: []const u8, id: u64, body: []const u8) state_mod.Comment {
    return .{
        .oid = oid,
        .id = id,
        .body = content(body),
        .header = fingerprint(text.headerOf(body)),
    };
}

fn both(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
) Allocator.Error![]const []const u8 {
    return std.mem.concat(arena, []const u8, &.{ a, b });
}

/// The kept comment `oid` as `body` shows it: its text and its header.
fn setKept(
    list: *std.ArrayList(state_mod.Comment),
    oid: []const u8,
    id: u64,
    body: []const u8,
) void {
    for (list.items) |*c| if (std.mem.eql(u8, c.oid, oid)) {
        c.id = id;
        c.body = content(body);
        c.header = fingerprint(text.headerOf(body));
        return;
    };
}

/// Those of `a` in `b`.
fn common(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (a) |x| if (contains(b, x)) try out.append(arena, x);
    return out.items;
}

/// Those of `a` not in `b`.
fn without(
    arena: Allocator,
    a: []const []const u8,
    b: []const []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (a) |x| if (!contains(b, x)) try out.append(arena, x);
    return out.items;
}

fn contains(set: []const []const u8, x: []const u8) bool {
    for (set) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}

/// A 403 in the words a forge says the token can't (Forgejo: "does not
/// have at least one of required scope(s)"; GitHub: "Resource not
/// accessible by personal access token" or "by integration"): the
/// token's, not one item's. The forge's words, not a URL's.
pub fn tokenRefused(problem: []const u8) bool {
    return std.mem.find(u8, problem, "required scope") != null or
        std.mem.find(u8, problem, "Resource not accessible by") != null;
}

/// GitHub's limits (checked on github.com): an issue's body 65536
/// characters, a comment 262144 bytes.
const github_body_chars = 65536;
const github_comment_bytes = 262144;
/// Starts the note on a text cut for GitHub: a text with it there is the
/// cut copy, not someone's edit to take in.
pub const cut_note = "_Cut for GitHub's limit";

fn codepoints(t: []const u8) usize {
    var n: usize = 0;
    for (t) |b| n += @intFromBool(b & 0xC0 != 0x80);
    return n;
}

/// Whether the copy of text `here` on `forge` is, or may be, one cut for
/// its limit: an edit of it there isn't one of the whole. By the note, and
/// by the length here (the note may have been edited away), with room for
/// the header and longer links.
pub fn maybeCut(
    forge: ic.Forge,
    here: []const u8,
    there: []const u8,
    what: enum { body, comment },
) bool {
    if (forge != .github) return false;
    if (std.mem.find(u8, there, cut_note) != null) return true;
    return switch (what) {
        .body => codepoints(here) > github_body_chars - 4096,
        .comment => here.len > github_comment_bytes - 4096,
    };
}

/// The byte where code point `k` starts (or the end).
fn byteOf(t: []const u8, k: usize) usize {
    var n: usize = 0;
    for (t, 0..) |b, at| if (b & 0xC0 != 0x80) {
        if (n == k) return at;
        n += 1;
    };
    return t.len;
}

/// `at` or before it, where no UTF-8 sequence is cut.
fn boundary(t: []const u8, at: usize) usize {
    var e = @min(at, t.len);
    while (e > 0 and e < t.len and t[e] & 0xC0 == 0x80) e -= 1;
    return e;
}

fn shortId(id: []const u8) []const u8 {
    return id[0..@min(7, id.len)];
}

test "fit: cut at a code point, with room for the note" {
    try testing.expectEqual(@as(usize, 3), codepoints("aé€"));
    try testing.expectEqual(@as(usize, 3), byteOf("aé€", 2));
    try testing.expectEqual(@as(usize, 1), boundary("aé", 2));
}

/// GitHub keeps one label of names that differ only in case (`Bug` and
/// `bug` here): as sets, ignoring case, either way round.
fn sameLabels(forge: ic.Forge, a: []const []const u8, b: []const []const u8) bool {
    if (forge != .github) return sameSet(a, b);
    return within(a, b) and within(b, a);
}

fn within(a: []const []const u8, b: []const []const u8) bool {
    for (a) |x| {
        for (b) |y| {
            if (std.ascii.eqlIgnoreCase(x, y)) break;
        } else return false;
    }
    return true;
}

/// On GitHub, the first of labels that differ only in case: it takes one.
fn oneCase(
    arena: Allocator,
    forge: ic.Forge,
    labels: []const []const u8,
) Allocator.Error![]const []const u8 {
    if (forge != .github) return labels;
    var out: std.ArrayList([]const u8) = .empty;
    for (labels) |l| if (!within(&.{l}, out.items)) try out.append(arena, l);
    return out.items;
}

fn sameSet(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a) |x| {
        for (b) |y| {
            if (std.mem.eql(u8, x, y)) break;
        } else return false;
    }
    return true;
}

/// Upstream's record (`recordExport`) that issue `uuid` is #`number` on `r`.
pub fn recordIssueLink(
    repo: anytype,
    arena: Allocator,
    uuid: []const u8,
    r: ic.Repository,
    number: u64,
) !void {
    _ = try repo.recordExport(arena, uuid, .{
        .forge = r.forge.displayName(),
        .number = number,
        .what = .{ .issue = try r.providerId(arena, number) },
    }, .{});
}

/// Upstream's record that comment `oid` of issue `uuid` is comment `id`
/// of #`number` on `r`.
pub fn recordCommentLink(
    repo: anytype,
    arena: Allocator,
    uuid: []const u8,
    r: ic.Repository,
    number: u64,
    oid: Oid,
    id: u64,
) !void {
    _ = try repo.recordExport(arena, uuid, .{
        .forge = r.forge.displayName(),
        .number = number,
        .what = .{ .comment = .{ .oid = oid, .provider_comment_id = try r.commentId(arena, id) } },
    }, .{});
}

/// Whether the issue is on `r`: one of its `Provider-ID`s is there.
pub fn linkedTo(r: ic.Repository, issue: HubIssue) bool {
    for (issue.provider_ids) |pid| if (r.numberOf(pid) != null) return true;
    return false;
}

/// How many of `issues` are on `r`.
pub fn linkedCount(r: ic.Repository, issues: []const HubIssue) usize {
    var n: usize = 0;
    for (issues) |issue| n += @intFromBool(linkedTo(r, issue));
    return n;
}

/// Oldest first; by UUID for the same time.
pub fn byCreated(_: void, a: HubIssue, b: HubIssue) bool {
    if (a.created != b.created) return a.created < b.created;
    return std.mem.lessThan(u8, a.id, b.id);
}

/// `github:o/r#12` or `github:o/r#comment-3`: its repository.
pub fn repositoryOf(provider_id: []const u8) ?ic.Repository {
    return ic.Repository.fromProviderId(provider_id);
}

pub const commentNumber = ic.Repository.commentNumber;

pub fn issueUrl(arena: Allocator, r: ic.Repository, number: u64) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "https://{s}/{s}/{s}/issues/{d}", .{
        r.host, r.owner, r.name, number,
    });
}

/// Text from forge `r`, with `issueUrl` of its own issues back as `#n`:
/// a `#n` there that names no issue here comes in as that URL, and goes
/// back as its author wrote it. Only a bare URL: not one inside a link,
/// or followed by more of a path or a fragment.
fn ownRefs(arena: Allocator, r: ic.Repository, t: []const u8) Allocator.Error![]const u8 {
    const prefix = try std.fmt.allocPrint(arena, "https://{s}/{s}/{s}/issues/", .{
        r.host, r.owner, r.name,
    });
    if (std.mem.find(u8, t, prefix) == null) return t;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, t, i, prefix)) |at| {
        var end = at + prefix.len;
        while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
        const digits = t[at + prefix.len .. end];
        const before_ok = at == 0 or !(std.ascii.isAlphanumeric(t[at - 1]) or
            t[at - 1] == '(' or t[at - 1] == '<' or t[at - 1] == '/');
        const after_ok = end == t.len or !(std.ascii.isAlphanumeric(t[end]) or
            t[end] == '/' or t[end] == '#' or t[end] == '?' or t[end] == '>' or t[end] == '_');
        const ok = digits.len > 0 and digits[0] != '0' and before_ok and after_ok;
        try out.appendSlice(arena, t[i..at]);
        if (ok) {
            try out.append(arena, '#');
            try out.appendSlice(arena, digits);
        } else try out.appendSlice(arena, t[at..end]);
        i = end;
    }
    try out.appendSlice(arena, t[i..]);
    return out.items;
}

test ownRefs {
    const a = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const r: ic.Repository = .{
        .forge = .forgejo,
        .host = "codeberg.org",
        .owner = "o",
        .name = "r",
    };
    const u = "https://codeberg.org/o/r/issues/";
    try std.testing.expectEqualStrings(
        "See #2. Fixed by #12, #3",
        try ownRefs(arena, r, "See " ++ u ++ "2. Fixed by " ++ u ++ "12, " ++ u ++ "3"),
    );
    // Links, more of a path, a fragment, another repository: as they are.
    const kept = "[x](" ++ u ++ "2) <" ++ u ++ "3> " ++ u ++ "4/files " ++ u ++
        "5#issuecomment-1 https://codeberg.org/o/other/issues/6 " ++ u;
    try std.testing.expectEqualStrings(kept, try ownRefs(arena, r, kept));
}

/// A comment's page on forge `r`: `…/issues/<n>#issuecomment-<id>`, the
/// issue's number there from its records; without one, the repository.
fn commentUrl(
    arena: Allocator,
    r: ic.Repository,
    issue: HubIssue,
    cid: []const u8,
) Allocator.Error![]const u8 {
    const repo_url = try std.fmt.allocPrint(arena, "https://{s}/{s}/{s}", .{
        r.host, r.owner, r.name,
    });
    const id = commentNumber(r, cid) orelse return repo_url;
    const n = for (issue.provider_ids) |pid| {
        if (r.numberOf(pid)) |x| break x;
    } else return repo_url;
    return std.fmt.allocPrint(arena, "{s}/issues/{d}#issuecomment-{d}", .{ repo_url, n, id });
}

/// The login a noreply address names on this forge:
/// `[id+]login@users.noreply.github.com`, `login@noreply.<host>`.
pub fn noreplyLogin(r: ic.Repository, email: []const u8) ?[]const u8 {
    const at = std.mem.findScalarLast(u8, email, '@') orelse return null;
    const local = email[0..at];
    const domain = email[at + 1 ..];
    const host_end = std.mem.findAny(u8, r.host, ":/") orelse r.host.len;
    const ok = switch (r.forge) {
        .github => std.ascii.eqlIgnoreCase(domain, "users.noreply.github.com"),
        .gitea, .forgejo => domain.len > "noreply.".len and
            std.ascii.startsWithIgnoreCase(domain, "noreply.") and
            std.ascii.eqlIgnoreCase(domain["noreply.".len..], r.host[0..host_end]),
    };
    if (!ok or local.len == 0) return null;
    const plus = std.mem.findScalar(u8, local, '+');
    return if (plus) |p| local[p + 1 ..] else local;
}

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const FakeForge = @import("../import/FakeForge.zig");
const TestRepo = @import("../engine/test_repo.zig").TestRepo;
const fields_fmt = @import("../format/fields.zig");
const Importer = @import("../import/Importer.zig").Importer;

const Fixture = struct {
    fx: TestRepo = .{},
    forge: FakeForge = undefined,
    arena: Allocator = undefined,
    repo: repo_mod.Repo(GitSim) = undefined,

    fn setUp(t: *Fixture, seed: u64) !void {
        t.arena, _, t.repo = try t.fx.open(seed);
        t.forge = .init(t.arena);
    }

    fn exporter(t: *Fixture) Exporter(GitSim, FakeForge) {
        return .init(t.repo, &t.forge, "codeberg");
    }

    fn run(t: *Fixture, options: Options) !Result {
        var e = t.exporter();
        return e.run(t.arena, options);
    }

    fn hub(t: *Fixture, id: []const u8) !HubIssue {
        return (try t.repo.find(t.arena, id)).?;
    }

    fn remoteOf(t: *Fixture, id: []const u8) !*FakeForge.Issue {
        const issue = try t.hub(id);
        for (issue.provider_ids) |pid| if (t.forge.repo.numberOf(pid)) |n| return t.forge.get(n).?;
        return error.NotExported;
    }
};

test "export: create, then nothing to do, then the hub's edits" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(41);
    _ = try t.forge.addPull("A pull request takes #1");
    const a = try t.repo.create(t.arena, .{
        .title = "Crash on start",
        .body = "It crashes.",
        .labels = &.{ "bug", "ui" },
        .assignees = &.{.byEmail("ada@noreply.codeberg.org")},
        .milestone = .{ .text = "v1" },
    }, .{});
    const said = try t.repo.comment(t.arena, a.id, .{ .text = "Same here" }, .{});
    const b = try t.repo.create(t.arena, .{ .title = "Old idea" }, .{});
    _ = try t.repo.setState(t.arena, b.id, .{ .state = .closed, .reason = "wontfix" }, .{});

    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(@as(usize, 2), r.count(.created));
    try testing.expectEqual(@as(usize, 2), t.forge.count());
    const ra = try t.remoteOf(a.id);
    try testing.expectEqual(@as(u64, 2), ra.number);
    try testing.expectEqualStrings("Crash on start", ra.title);
    const sa = text.strip(ra.body);
    try testing.expectEqualStrings(a.id, sa.marker.?.issue);
    try testing.expectEqualStrings("It crashes.", sa.text);
    try testing.expectEqualStrings("ui", ra.labels[1]);
    try testing.expectEqualStrings("ada", ra.assignees[0]);
    try testing.expectEqualStrings("v1", ra.milestone.?);
    try testing.expectEqual(@as(usize, 1), ra.comments.items.len);
    const sc = text.strip(ra.comments.items[0].body);
    const hex = said.tip.hex();
    try testing.expectEqualStrings(hex.slice(), sc.marker.?.comment);
    try testing.expectEqualStrings("Same here", sc.text);
    const rb = try t.remoteOf(b.id);
    try testing.expectEqual(ic.State.closed, rb.state);
    try testing.expectEqual(@as(?ic.StateReason, null), rb.state_reason);
    // The records are upstream's.
    const ha = try t.hub(a.id);
    try testing.expectEqualStrings("forgejo:acme/app#2", ha.provider_ids[0]);
    try testing.expectEqual(@as(usize, 0), ha.conflicts.len);

    // Again: nothing.
    const writes = t.forge.writes;
    const r2 = try t.run(.{});
    try testing.expectEqual(@as(u32, 0), r2.writes);
    try testing.expectEqual(writes, t.forge.writes);
    try testing.expectEqual(@as(usize, 2), r2.count(.unchanged));

    // The hub's edits go over.
    _ = try t.repo.edit(t.arena, a.id, .{
        .title = "Crash at start",
        .remove_labels = &.{"ui"},
    }, .{});
    _ = try t.repo.commentEvent(t.arena, a.id, .{
        .target = said.tip,
        .event = .edit,
        .text = "Same here, on 1.2",
    }, .{});
    const late = try t.repo.comment(t.arena, a.id, .{ .text = "Fixed?" }, .{});
    _ = late;
    const r3 = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r3.failures.len);
    try testing.expectEqualStrings("Crash at start", ra.title);
    try testing.expectEqual(@as(usize, 1), ra.labels.len);
    try testing.expectEqual(@as(usize, 2), ra.comments.items.len);
    try testing.expectEqualStrings("Same here, on 1.2", text.strip(ra.comments.items[0].body).text);
    try testing.expectEqualStrings("Fixed?", text.strip(ra.comments.items[1].body).text);
    const r4 = try t.run(.{});
    try testing.expectEqual(@as(u32, 0), r4.writes);

    // A comment deleted here goes there.
    _ = try t.repo.commentEvent(t.arena, a.id, .{ .target = said.tip, .event = .delete }, .{});
    _ = try t.run(.{});
    try testing.expect(ra.comments.items[0].deleted);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: a crash after the forge made the issue, or a comment" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(42);
    const a = try t.repo.create(t.arena, .{ .title = "One" }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "First" }, .{});
    _ = try t.repo.create(t.arena, .{ .title = "Two" }, .{});
    // check, me, createdBy: the create is call 3.
    t.forge.fail_at = .{ .call = 3, .err = error.Network, .after = true };
    const r = try t.run(.{});
    try testing.expectEqual(error.Network, r.stopped.?);
    try testing.expectEqual(@as(usize, 1), t.forge.count());
    t.forge.fail_at = null;
    // The losing response predates a change of credentials.
    t.forge.account = .{ .login = "ada", .id = 901 };
    const r2 = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r2.failures.len);
    try testing.expectEqual(@as(usize, 2), t.forge.count());
    try testing.expectEqual(@as(u32, 1), r2.done[0].repaired);
    try testing.expectEqual(@as(usize, 1), (try t.remoteOf(a.id)).comments.items.len);

    // A comment posted, not recorded.
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Second" }, .{});
    const before = t.forge.calls;
    // check, me, createdBy, comments (the marker scan), createComment.
    t.forge.fail_at = .{ .call = before + 4, .err = error.Network, .after = true };
    _ = try t.run(.{});
    t.forge.fail_at = null;
    const r3 = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r3.failures.len);
    const ra = try t.remoteOf(a.id);
    try testing.expectEqual(@as(usize, 2), ra.comments.items.len);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: a failed search for copies made before is searched once, and lists nothing again" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(49);
    _ = try t.repo.create(t.arena, .{ .title = "One" }, .{});
    _ = try t.repo.create(t.arena, .{ .title = "Two" }, .{});
    // check, me, createdBy: the search is call 2.
    t.forge.fail_at = .{ .call = 2, .err = error.NotFound };
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 2), r.failures.len);
    for (r.failures) |f| {
        try testing.expectEqual(error.NotFound, f.err);
        try testing.expect(std.mem.startsWith(u8, f.problem, "searching for copies made before"));
    }
    try testing.expectEqual(@as(u32, 3), t.forge.calls);
    try testing.expectEqual(@as(usize, 0), t.forge.count());
    // The search's 404 isn't an issue gone there: no listing of every one.
    var store = try state_mod.Store(GitSim).init(t.repo.backend, "codeberg");
    const st = (try store.load(t.arena, null)).?;
    try testing.expect(!st.relist);
    t.forge.fail_at = null;
    const r2 = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r2.failures.len);
    try testing.expectEqual(@as(usize, 2), t.forge.count());
}

test "export: a done state without a Reason closes with what its name says" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(48);
    t.forge.repo = try ic.Repository.parse("github:acme/app");
    const c = try t.repo.create(t.arena, .{ .title = "Same as another" }, .{});
    _ = try t.repo.setState(t.arena, c.id, .{ .state = .{ .other = "duplicate" } }, .{});
    const d = try t.repo.create(t.arena, .{ .title = "Not doing it" }, .{});
    _ = try t.repo.setState(t.arena, d.id, .{ .state = .{ .other = "wontfix" } }, .{});
    _ = try t.run(.{});
    const rc = try t.remoteOf(c.id);
    try testing.expectEqual(ic.State.closed, rc.state);
    try testing.expectEqual(ic.StateReason.duplicate, rc.state_reason.?);
    try testing.expectEqual(ic.StateReason.not_planned, (try t.remoteOf(d.id)).state_reason.?);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: an issue imported from the forge isn't made again or rewritten" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(43);
    // Someone opened it on the forge, with a comment.
    const made = try t.forge.createIssue(t.arena, .{
        .title = "From the forge",
        .body = "Theirs.",
    });
    const i = t.forge.get(made.number).?;
    i.author = "ada";
    _ = try t.forge.createComment(t.arena, made.number, "On the forge");
    i.comments.items[0].author = "bob";
    var im = Importer(GitSim, FakeForge).init(t.repo, &t.forge);
    const p = try im.plan(t.arena, .{ .state = .all });
    const ir = try im.apply(t.arena, p, null, .{});
    const id = ir.done[0].id;
    // Then a comment here.
    _ = try t.repo.comment(t.arena, id, .{ .text = "From the hub" }, .{});
    const writes = t.forge.writes;
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(@as(usize, 1), t.forge.count());
    try testing.expectEqualStrings("Theirs.", i.body);
    try testing.expectEqual(@as(usize, 2), i.comments.items.len);
    try testing.expectEqualStrings("From the hub", text.strip(i.comments.items[1].body).text);
    try testing.expectEqual(writes + 1, t.forge.writes);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: upstream's --cross-platform; deletes; a lost state" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(44);
    const foreign = try t.repo.create(t.arena, .{
        .title = "From GitHub",
        .original = .{ .provider_id = "github:acme/app#9" },
    }, .{});
    const mine = try t.repo.create(t.arena, .{ .title = "Mine" }, .{});
    // Exported to another forge (a record, not the root): not skipped.
    const elsewhere = try t.repo.create(t.arena, .{ .title = "Exported elsewhere" }, .{});
    _ = try t.repo.recordExport(t.arena, elsewhere.id, .{
        .forge = "GitHub",
        .number = 4,
        .what = .{ .issue = "github:acme/app#4" },
    }, .{});
    const r = try t.run(.{ .cross_platform = false });
    try testing.expectEqual(@as(usize, 1), r.count(.skipped));
    try testing.expectEqual(@as(usize, 2), t.forge.count());
    // Gone here, gone there: then only the two issues below.
    _ = try t.repo.setDeleted(t.arena, elsewhere.id, .{}, .{});
    _ = try t.run(.{});
    try testing.expectEqual(@as(usize, 2), t.forge.count());
    const rf = try t.remoteOf(foreign.id);
    const origin = "on [GitHub #9](https://github.com/acme/app/issues/9)";
    try testing.expect(std.mem.find(u8, rf.body, origin) != null);

    // Lost state: rebuilt from the history and the forge, nothing made twice.
    try t.repo.backend.updateRefs(&.{.{
        .name = "refs/issuez-mirror/codeberg",
        .op = .{ .delete = (try t.repo.backend.resolveRef("refs/issuez-mirror/codeberg")).? },
    }});
    const r2 = try t.run(.{});
    try testing.expectEqual(@as(u32, 0), r2.writes);
    try testing.expectEqual(@as(usize, 2), t.forge.count());

    // Deleted here: gone there; where the API can't, closed with a note.
    _ = try t.repo.setDeleted(t.arena, mine.id, .{}, .{});
    _ = try t.run(.{});
    try testing.expectEqual(@as(usize, 1), t.forge.count());
    t.forge.can_delete = false;
    _ = try t.repo.setDeleted(t.arena, foreign.id, .{}, .{});
    _ = try t.run(.{});
    try testing.expectEqual(ic.State.closed, rf.state);
    try testing.expect(std.mem.find(u8, rf.body, "_Deleted._") != null);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: a delete the forge refuses (no admin) closes the issue, the next go on" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(49);
    const a = try t.repo.create(t.arena, .{ .title = "Old" }, .{});
    _ = try t.run(.{});
    const copy = try t.remoteOf(a.id);
    t.forge.delete_forbidden = true;
    _ = try t.repo.setDeleted(t.arena, a.id, .{}, .{});
    const b = try t.repo.create(t.arena, .{ .title = "New" }, .{});
    const r = try t.run(.{});
    try testing.expect(r.stopped == null);
    try testing.expectEqual(ic.State.closed, copy.state);
    try testing.expect(std.mem.find(u8, copy.body, "_Deleted._") != null);
    _ = try t.remoteOf(b.id);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: an assignee the forge refuses; the write budget" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(45);
    const a = try t.repo.create(t.arena, .{
        .title = "Assigned",
        .assignees = &.{.byEmail("eve@noreply.codeberg.org")},
    }, .{});
    _ = try t.repo.create(t.arena, .{ .title = "Second" }, .{});
    _ = try t.repo.create(t.arena, .{ .title = "Third" }, .{});
    const capped = try t.run(.{ .max_writes = 1 });
    try testing.expectEqual(error.WriteBudget, capped.stopped.?);
    try testing.expectEqual(@as(u32, 1), capped.writes);
    try testing.expectEqual(@as(usize, 0), t.forge.count());
    const r = try t.run(.{ .max_writes = 2 });
    try testing.expectEqual(error.WriteBudget, r.stopped.?);
    try testing.expectEqualStrings("eve", r.done[0].unassigned[0]);
    try testing.expectEqual(@as(usize, 1), t.forge.count());
    try testing.expectEqual(@as(usize, 0), (try t.remoteOf(a.id)).assignees.len);
    const r2 = try t.run(.{});
    try testing.expectEqual(@as(usize, 2), r2.count(.created));
    try testing.expectEqual(@as(usize, 3), t.forge.count());
    // The refused one isn't tried again and again.
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export, then import from that forge: nothing new" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(46);
    const a = try t.repo.create(t.arena, .{
        .title = "From GitHub",
        .original = .{ .provider_id = "github:acme/app#9" },
    }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Hello" }, .{});
    _ = try t.run(.{});
    var im = Importer(GitSim, FakeForge).init(t.repo, &t.forge);
    const p = try im.plan(t.arena, .{ .state = .all });
    try testing.expectEqual(@as(usize, 1), p.items.len);
    // Linked, not imported again: nothing to add.
    const it = p.items[0];
    try testing.expectEqual(@import("../import/Importer.zig").Action.unchanged, it.action);
    try testing.expectEqual(@as(?u32, 0), it.new_comments);
    try testing.expect(it.state == null);
}

test noreplyLogin {
    const gh = try ic.Repository.parse("github:o/r");
    try testing.expectEqualStrings("ada", noreplyLogin(gh, "123+ada@users.noreply.github.com").?);
    try testing.expectEqualStrings("ada", noreplyLogin(gh, "ada@users.noreply.github.com").?);
    try testing.expect(noreplyLogin(gh, "ada@example.com") == null);
    const fj = try ic.Repository.parse("forgejo:o/r");
    try testing.expectEqualStrings("ada", noreplyLogin(fj, "ada@noreply.codeberg.org").?);
    try testing.expect(noreplyLogin(fj, "ada@noreply.gitea.com") == null);
}

test "export: links name each copy's instance" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(48);
    const a = try t.repo.create(t.arena, .{ .title = "One" }, .{});
    _ = try t.repo.recordExport(t.arena, a.id, .{
        .forge = "GitHub",
        .number = 5,
        .what = .{ .issue = "github:acme/app#5" },
    }, .{});
    // A self-hosted Forgejo's copy: its ID names the instance.
    _ = try t.repo.recordExport(t.arena, a.id, .{
        .forge = "Forgejo",
        .number = 7,
        .what = .{ .issue = "forgejo:git.example.com/team/app#7" },
    }, .{});
    const own = try ic.Repository.parseUrl("forgejo:git.example.com/team/app");
    const github = try ic.Repository.parse("github:acme/app");
    _ = try t.run(.{ .repositories = &.{ t.forge.repo, github, own } });
    try testing.expectEqualStrings(
        "_Opened by **Sim User** · also on [GitHub #5](https://github.com/acme/app/issues/5)" ++
            ", [Forgejo #7](https://git.example.com/team/app/issues/7)_",
        text.headerOf((try t.remoteOf(a.id)).body),
    );
}

test "export: a new forge's link reaches the headers of copies made before" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(47);
    const a = try t.repo.create(t.arena, .{ .title = "One" }, .{});
    _ = try t.run(.{});
    const copy = try t.remoteOf(a.id);
    try testing.expect(std.mem.find(u8, text.headerOf(copy.body), "also on") == null);
    // Then the issue goes to GitHub too (its record, as a mirror run writes it).
    _ = try t.repo.recordExport(t.arena, a.id, .{
        .forge = "GitHub",
        .number = 5,
        .what = .{ .issue = "github:acme/app#5" },
    }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 1), r.count(.updated));
    const f = text.headerOf(copy.body);
    try testing.expect(std.mem.endsWith(
        u8,
        f,
        " · also on [GitHub #5](https://github.com/acme/app/issues/5)_",
    ));
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: an assignee replaced by one the forge refuses: the old one goes, once" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(47);
    const a = try t.repo.create(t.arena, .{
        .title = "Assigned",
        .assignees = &.{.byEmail("ada@noreply.codeberg.org")},
    }, .{});
    _ = try t.run(.{});
    try testing.expectEqual(@as(usize, 1), (try t.remoteOf(a.id)).assignees.len);
    // eve isn't a collaborator there: Forgejo's edit answers 500.
    _ = try t.repo.edit(t.arena, a.id, .{
        .set_assignees = &.{.byEmail("eve@noreply.codeberg.org")},
    }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqualStrings("eve", r.done[0].unassigned[0]);
    try testing.expectEqual(@as(usize, 0), (try t.remoteOf(a.id)).assignees.len);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: deleted here and there already, where the API can't delete: dropped once" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(48);
    t.forge.can_delete = false;
    const a = try t.repo.create(t.arena, .{ .title = "Spam" }, .{});
    _ = try t.run(.{});
    (try t.remoteOf(a.id)).deleted = true;
    _ = try t.repo.setDeleted(t.arena, a.id, .{}, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(@as(usize, 1), r.count(.deleted));
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: a 403 on one issue fails it alone; one everywhere stops the run" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(49);
    const a = try t.repo.create(t.arena, .{ .title = "First" }, .{});
    const b = try t.repo.create(t.arena, .{ .title = "Second" }, .{});
    _ = try t.run(.{});
    // a's author blocked the account there.
    t.forge.forbidden = (try t.remoteOf(a.id)).number;
    for ([_][]const u8{ a.id, b.id }) |id| {
        _ = try t.repo.comment(t.arena, id, .{ .text = "Hi" }, .{});
    }
    const r = try t.run(.{});
    try testing.expect(r.stopped == null);
    try testing.expectEqual(@as(usize, 1), r.failures.len);
    try testing.expectEqual(error.Forbidden, r.failures[0].err);
    try testing.expectEqual(@as(usize, 1), (try t.remoteOf(b.id)).comments.items.len);
    // The account may push nowhere: the run stops.
    t.forge.collaborators = &.{"ada"};
    t.forge.forbidden = (try t.remoteOf(b.id)).number;
    _ = try t.repo.comment(t.arena, b.id, .{ .text = "Again" }, .{});
    try testing.expectEqual(error.Forbidden, (try t.run(.{})).stopped.?);
}

test "export: a comment the forge refuses fails alone; the ones after it go" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(50);
    t.forge.max_body = 200;
    const a = try t.repo.create(t.arena, .{ .title = "Logs" }, .{});
    const long: [300]u8 = @splat('x');
    _ = try t.repo.comment(t.arena, a.id, .{ .text = &long }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Short" }, .{});
    for (0..2) |_| {
        const r = try t.run(.{});
        try testing.expectEqual(@as(usize, 1), r.failures.len);
        try testing.expectEqual(error.Rejected, r.failures[0].err);
        try testing.expectEqual(@as(usize, 1), (try t.remoteOf(a.id)).comments.items.len);
    }
}

test "export: a GitHub without `duplicate` as a close's reason gets not planned, once" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(51);
    t.forge.repo = try ic.Repository.parse("github:acme/app");
    t.forge.no_duplicate_reason = true;
    const a = try t.repo.create(t.arena, .{ .title = "Same as #1" }, .{});
    _ = try t.repo.setState(t.arena, a.id, .{ .state = .closed, .reason = "duplicate" }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    const there = try t.remoteOf(a.id);
    try testing.expectEqual(ic.State.closed, there.state);
    try testing.expectEqual(ic.StateReason.not_planned, there.state_reason.?);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: an assignee GitHub refuses beside a close as duplicate leaves `duplicate` alone" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(52);
    t.forge.repo = try ic.Repository.parse("github:acme/app");
    const a = try t.repo.create(t.arena, .{ .title = "Same as the other" }, .{});
    _ = try t.run(.{});
    // eve isn't a collaborator: the edit's 422 is about her, not the reason.
    _ = try t.repo.edit(t.arena, a.id, .{
        .set_assignees = &.{.byEmail("eve@users.noreply.github.com")},
    }, .{});
    _ = try t.repo.setState(t.arena, a.id, .{ .state = .closed, .reason = "duplicate" }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(ic.StateReason.duplicate, (try t.remoteOf(a.id)).state_reason.?);
    try testing.expectEqualStrings("eve", r.done[0].unassigned[0]);
    // The next close as duplicate goes as one.
    const b = try t.repo.create(t.arena, .{ .title = "Same again" }, .{});
    _ = try t.repo.setState(t.arena, b.id, .{ .state = .closed, .reason = "duplicate" }, .{});
    _ = try t.run(.{});
    try testing.expectEqual(ic.StateReason.duplicate, (try t.remoteOf(b.id)).state_reason.?);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}

test "export: a 403 on every issue stops the push: three in a row, or a token's scope at once" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(53);
    var ids: [5][]const u8 = undefined;
    for (&ids, 0..) |*id, k| {
        const title = try std.fmt.allocPrint(t.arena, "Issue {d}", .{k});
        id.* = (try t.repo.create(t.arena, .{ .title = title }, .{})).id;
    }
    _ = try t.run(.{});
    for (ids) |id| _ = try t.repo.comment(t.arena, id, .{ .text = "More" }, .{});
    t.forge.forbidden_all = "blocked";
    const r = try t.run(.{});
    try testing.expectEqual(error.Forbidden, r.stopped.?);
    try testing.expectEqual(@as(usize, 3), r.failures.len);
    t.forge.forbidden_all = "token does not have at least one of required scope(s)";
    const scoped = try t.run(.{});
    try testing.expectEqual(error.Forbidden, scoped.stopped.?);
    try testing.expectEqual(@as(usize, 1), scoped.failures.len);
}

test "export: a comment that fails for good lets the next go; one that fails otherwise holds them" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(54);
    t.forge.fail_comment = "boom";
    const a = try t.repo.create(t.arena, .{ .title = "Order" }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "boom" }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "after" }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 1), r.failures.len);
    try testing.expect(!r.failures[0].refused);
    // In order: the one after waits for it.
    try testing.expectEqual(@as(usize, 0), (try t.remoteOf(a.id)).comments.items.len);
    t.forge.fail_comment = null;
    _ = try t.run(.{});
    const there = (try t.remoteOf(a.id)).comments.items;
    try testing.expectEqual(@as(usize, 2), there.len);
    try testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, there[1].body, "\n"), "after"));
}

test "export: a close Forgejo refuses for a dependency here unseen waits; the rest goes" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(55);
    const a = try t.repo.create(t.arena, .{ .title = "Waits" }, .{});
    _ = try t.run(.{});
    // A dependency made there on an issue the hub doesn't have.
    const other = try t.forge.openBy("ada", "Elsewhere", "");
    try (try t.remoteOf(a.id)).blockers.append(t.forge.gpa, other);
    _ = try t.repo.edit(t.arena, a.id, .{ .title = "Waits, done" }, .{});
    _ = try t.repo.setState(t.arena, a.id, .{ .state = .closed, .reason = "completed" }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 1), r.failures.len);
    try testing.expect(r.failures[0].refused);
    try testing.expectEqualStrings("Waits, done", (try t.remoteOf(a.id)).title);
    try testing.expectEqual(ic.State.open, (try t.remoteOf(a.id)).state);
}

test "export: a comment over GitHub's bytes is cut on a UTF-8 boundary" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(56);
    t.forge.repo = try ic.Repository.parse("github:acme/app");
    const a = try t.repo.create(t.arena, .{ .title = "Long" }, .{});
    var long: std.ArrayList(u8) = .empty;
    for (0..90_001) |_| try long.appendSlice(t.arena, "€");
    _ = try t.repo.comment(t.arena, a.id, .{ .text = long.items }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    const body = (try t.remoteOf(a.id)).comments.items[0].body;
    try testing.expect(body.len <= 262_144);
    try testing.expect(std.unicode.utf8ValidateSlice(body));
    try testing.expect(std.mem.find(u8, body, cut_note) != null);
}

test tokenRefused {
    try testing.expect(tokenRefused("token does not have at least one of required scope(s)"));
    try testing.expect(tokenRefused("Resource not accessible by integration"));
    // A URL's words aren't the forge's.
    const url = "github.com refused repos/telescope/scope-lab/issues/1: blocked";
    try testing.expect(!tokenRefused(url));
}

test "export: no `duplicate` there and a refused assignee in one edit: both off, once" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(57);
    t.forge.repo = try ic.Repository.parse("github:acme/app");
    t.forge.no_duplicate_reason = true;
    const a = try t.repo.create(t.arena, .{ .title = "Same as the other" }, .{});
    _ = try t.run(.{});
    _ = try t.repo.edit(t.arena, a.id, .{
        .set_assignees = &.{.byEmail("eve@users.noreply.github.com")},
    }, .{});
    _ = try t.repo.setState(t.arena, a.id, .{ .state = .closed, .reason = "duplicate" }, .{});
    const r = try t.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    const there = try t.remoteOf(a.id);
    try testing.expectEqual(ic.State.closed, there.state);
    try testing.expectEqual(ic.StateReason.not_planned, there.state_reason.?);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{})).writes);
}
