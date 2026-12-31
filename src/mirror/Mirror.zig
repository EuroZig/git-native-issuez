//! A mirror run (docs/mirror.md): every forge's changes into this
//! repository, then every forge brought to it.
//!
//! 1. **Pull**, per forge: its issues, compared with what the forge showed
//!    at the last run (the snapshot in `refs/issuez-mirror/<name>`). An
//!    issue whose `updated_at` and comment count didn't move is skipped.
//!    What differs is a change, with who made it and when from the
//!    forge's timeline. Issues opened there are imported; copies this
//!    repository made are recognised by their marker; linked issues gone
//!    from the list are looked up: deleted (404/410) or transferred.
//! 2. **Apply**, per issue, the changes of every forge in time order:
//!    title, body, state and milestone are written when the change is
//!    later than this repository's own last change of that field (its
//!    author time, kept between the last run and now so a wrong clock
//!    can't win); labels and assignees are added and removed as on the
//!    forge; comments are added, edited and deleted. Nothing is left in
//!    conflict. More deletes than `max_deletes` in one run are held until
//!    `confirm`.
//! 3. **Push**, per forge: `Exporter`. The snapshot of an issue a pull
//!    changed is dropped first, so the push compares with what the forge
//!    shows now and sends only what this repository's winners are.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ic = @import("../import/contract.zig");
const repo_mod = @import("../engine/repo.zig");
const issue_model = @import("../model/issue.zig");
const repo_config = @import("../engine/repo_config.zig");
const state_mod = @import("state.zig");
const text = @import("text.zig");
const refs = @import("refs.zig");
const labels_mod = @import("labels.zig");
const labels_fmt = @import("../format/labels.zig");
const core_fmt = @import("../format/core.zig");
const exporter = @import("Exporter.zig");
const milestones_mod = @import("milestones.zig");
const milestone_mod = @import("../engine/milestone.zig");
const images = @import("images.zig");
const attachments_mod = @import("../engine/attachments.zig");
const importer = @import("../import/Importer.zig");
const import_cli = @import("../import/cli.zig");
const object = @import("../backend/object.zig");
const fields_fmt = @import("../format/fields.zig");
const uuid_fmt = @import("../format/uuid.zig");
const purge = @import("../engine/purge.zig");

const Oid = object.Oid;
const Signature = object.Signature;
const HubIssue = issue_model.Issue;
const fingerprint = state_mod.fingerprint;

pub const Options = struct {
    dry_run: bool = false,
    /// Filter new imports, without hiding existing copies from reconciliation.
    import_state: ic.StateFilter = .all,
    /// Forge writes per forge in one run.
    max_writes: u32 = 500,
    /// Deletes (issues, comments, a label off issues) held beyond this.
    max_deletes: u32 = 10,
    /// Let held deletes through.
    confirm: bool = false,
    /// Link the proposed pairs (`mirror link`).
    link: bool = false,
    /// Keep the proposed pairs apart for good (`mirror link --reject`).
    reject: bool = false,
    /// `mirrors.deletions = mirror`: deletes go everywhere.
    deletions: bool = true,
    /// Only these issues (an event's, a webhook's): each read from the
    /// forges by its number instead of listing them all, and only they
    /// are pushed. Empty: every issue. What only a whole listing shows
    /// (other issues' deletes and transfers, look-alikes) waits for the
    /// next full run.
    only: []const Only = &.{},
    /// List every issue on every forge this run, not only what changed
    /// since the last listing.
    full: bool = false,
    /// A listing of every issue at least this often (seconds, the hub's
    /// clock): what a listing of changes doesn't show (deletes,
    /// transfers, reactions, on some forges comment edits and links) waits
    /// for it.
    full_every: i64 = 24 * 60 * 60,
    /// A listing of what changed, also when `full_every` has gone by or
    /// the state was combined with another host's: a pre-push hook's run,
    /// while a scheduled one lists every issue. Not a mirror's first run.
    incremental: bool = false,
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// How far back before the last listing a listing of changes reaches:
/// for writes that landed while it ran, and for clocks a little apart.
pub const listing_overlap: i64 = 10 * 60;

/// Since when a run lists the issues of the forge `r` with state `st`:
/// what changed since its last listing, or null for every issue (the
/// first run, `full`, or `full_every` gone by). `now` is the hub's clock.
pub fn listingSince(st: *const state_mod.State, options: Options, now: i64, r: ic.Repository) ?i64 {
    if (options.full or options.link or options.reject) return null;
    if (st.listed == 0 or st.relist) return null;
    const due = st.full == 0 or now - st.full >= options.full_every;
    if (due and !options.incremental) return null;
    // Its url spelled otherwise since (`Acme/App` for `acme/app`):
    // records without the instance match it exactly, so every copy
    // is looked at once and linked again by its marker.
    if (!sameSpelling(st, r)) return null;
    return st.listed - listing_overlap;
}

fn sameSpelling(st: *const state_mod.State, r: ic.Repository) bool {
    var buf: [512]u8 = undefined;
    const url = std.fmt.bufPrint(&buf, "{f}", .{r}) catch return false;
    return std.mem.eql(u8, st.url, url) and
        (st.host.len == 0 or std.mem.eql(u8, st.host, r.host));
}

/// An issue for `Options.only`.
pub const Only = union(enum) {
    /// An issue here, by its full ID.
    issue: []const u8,
    /// Issue `number` on the mirror named `target`: linked to one here,
    /// or opened there and imported. `seen`: what an event showed of it.
    forge: struct { target: []const u8, number: u64, seen: ?Seen = null },
};

/// What an event showed of an issue there (its webhook's payload,
/// `event.parse`). The mirror's state saw the issue there as late or
/// later, with as many comments: the event brings nothing the mirror
/// hasn't seen, and the run leaves it without asking the forge
/// (`Result.current`); what changed here goes with the next run.
pub const Seen = struct {
    /// The issue's `updated_at` there, seconds.
    updated: i64,
    comments: u32,
    /// A comment event's comment: an edit moves no issue's `updated_at`,
    /// so its text must be the state's too.
    comment: ?struct { id: u64, body: []const u8 } = null,
};

pub const Pulled = struct {
    target: []const u8,
    /// Issues opened on that forge, imported here.
    imported: u32 = 0,
    /// Hub writes for changes made there.
    applied: u32 = 0,
    /// Changes there older than this repository's own: kept here, sent back.
    kept_here: u32 = 0,
    /// Copies of this repository's issues found by their marker, linked.
    linked: u32 = 0,
    /// Issues there that left the repository (transferred).
    transferred: u32 = 0,
    /// Closed there by a commit that names another issue: reopened.
    wrong_closes: u32 = 0,
    /// Issues there that look like one here: waiting for `mirror link`.
    proposed: u32 = 0,
    /// Issues and comments there marked as copies by someone other than
    /// the mirror's accounts: their marker dropped, taken as theirs.
    foreign_markers: u32 = 0,
    /// Copies the mirror made of an issue or comment this repository
    /// doesn't have (purged, or another hub's): left alone.
    unknown_markers: u32 = 0,
    /// Issues and comments people sent through the forge from their
    /// clones: an issue under the UUID it has there, a comment with
    /// `X-Sent-Commit`.
    sent: u32 = 0,
    /// Comments a moderator hid there (deleted here and elsewhere), or
    /// unhid (restored here). Looked at in a full listing.
    hidden: u32 = 0,
    unhidden: u32 = 0,
};

pub const Result = struct {
    pulled: []const Pulled,
    pushed: []const exporter.Result,
    /// Deletes not applied: more than `max_deletes`, without `confirm`.
    held: []const Held = &.{},
    failures: []const Failure = &.{},
    /// A forge that stopped the run (rate limit, network).
    stopped: ?anyerror = null,
    problem: []const u8 = "",
    /// Issues on a forge whose milestone was a name only, now linked to
    /// the catalog milestone with it (imported before imports linked).
    milestones_linked: u32 = 0,
    /// Issues of `Options.only` whose event the mirror had seen (`Seen`):
    /// not read.
    current: u32 = 0,
    /// Relations written to the forges, or with `dry_run` to write.
    links: []const LinkWrite = &.{},
    /// With `dry_run`: the other writes a run would make after the push
    /// (milestones, images, reactions), each in words.
    planned: []const Planned = &.{},
};

/// A write a dry run leaves: on `target`, issue `number` there (null:
/// the repository's, a milestone), `what` it would do.
pub const Planned = struct { target: []const u8, number: ?u64 = null, what: []const u8 };

pub const Held = struct { target: []const u8, number: u64, what: []const u8 };
pub const Failure = struct {
    target: []const u8,
    number: ?u64,
    err: anyerror,
    problem: []const u8,
    /// One item the forge refused (a relation, a reaction): the rest
    /// landed, and it is sent again next run.
    refused: bool = false,
};

/// Issue `number` there gets (`add`) or loses `other` as a blocker or
/// a child. On Forgejo both are the one dependency of `number` on `other`.
pub const LinkWrite = struct {
    target: []const u8,
    number: u64,
    other: u64,
    kind: @FieldType(ic.Link, "kind"),
    add: bool,
};

pub fn Mirror(comptime B: type, comptime F: type) type {
    ic.assertForge(F);
    return struct {
        const Self = @This();
        const Repo = repo_mod.Repo(B);
        const Store = state_mod.Store(B);
        const Import = importer.Importer(B, F);

        pub const Error = Repo.Error || ic.SourceError || Store.Error || error{WriteBudget};

        pub const Target = struct {
            /// Its name in `.gitissuez`: the state ref's.
            name: []const u8,
            forge: *F,
            /// The default mirror (`RepoConfig.defaultMirror`): its people's
            /// logins are this repository's, `#n` of an issue not on a forge
            /// links to its copy, and commits' numbers are its by default.
            is_default: bool = false,
            /// Logins on it by email that the hub learnt outside a mirror
            /// run: `git issue import`'s user cache
            /// (`.git/issue-user-cache.<platform>`), for people it knew
            /// by their profile's email. Null: none.
            logins: ?exporter.Logins = null,
        };

        repo: Repo,
        targets: []const Target,
        config: ?*const repo_config.RepoConfig = null,
        /// The git remote the run syncs with (this clone's, as `git issue
        /// sync` picks it); null: none.
        remote: ?[]const u8 = null,

        /// Decision 7: priority and workflow state as prefixed labels.
        fn labelMap(self: *const Self) labels_mod.Map {
            var m: labels_mod.Map = .{
                .workflow_states = self.repo.workflowStates() orelse &.{},
            };
            if (self.config) |c| {
                const p = c.settings.priority_label;
                const w = c.settings.workflow_label;
                m.priority = if (p.len > 0) p else null;
                m.workflow = if (w.len > 0) w else null;
            }
            return m;
        }

        pub fn init(repo: Repo, targets: []const Target) Self {
            return .{ .repo = repo, .targets = targets };
        }

        /// A change a forge made, to apply here.
        const Change = struct {
            uuid: []const u8,
            target: usize,
            time: i64,
            actor: ic.User,
            what: What,
            /// A body or comment edit whose editor the forge doesn't say:
            /// credited to the author, with a note (decision 13).
            editor_unknown: bool = false,
            /// A new comment its author sent from their clone: the commit
            /// it was there (`X-Sent-Commit`).
            sent: ?[]const u8 = null,
            observed_body: ?state_mod.Fingerprint = null,
            /// On an issue the mirror hadn't seen there (`pullUnseen`):
            /// against the change here as it is dated, whenever the last
            /// run was. That run saw neither.
            unseen: bool = false,

            const What = union(enum) {
                title: []const u8,
                body: []const u8,
                state: struct { state: ic.State, reason: ?ic.StateReason },
                milestone: []const u8,
                priority: ?core_fmt.Priority,
                workflow: ?[]const u8,
                labels: struct { add: []const []const u8, remove: []const []const u8 },
                assignees: struct { add: []const ic.User, remove: []const []const u8 },
                comment_new: ic.Comment,
                comment_edit: struct { oid: Oid, text: []const u8, at: i64 },
                comment_delete: Oid,
                comment_restore: Oid,
                issue_delete,
                /// Its conversation locked (with the reason) or unlocked.
                lock: struct { on: bool, reason: ?[]const u8 },
            };

            fn order(_: void, a: Change, b: Change) bool {
                if (a.time != b.time) return a.time < b.time;
                return a.target < b.target;
            }

            fn isDelete(c: Change) bool {
                return switch (c.what) {
                    .comment_delete, .issue_delete => true,
                    else => false,
                };
            }
        };

        /// `#n` of a forge's text to this repository's numbers.
        const RefIn = struct {
            ctx: *const Ctx,
            target: usize,

            fn textIn(
                context: ?*const anyopaque,
                arena: Allocator,
                t: []const u8,
            ) Allocator.Error![]const u8 {
                const numbers: refs.Map = .{ .context = context, .call = map };
                const mentions: refs.Mentions = .{ .context = context, .call = mentionIn };
                // Text coming in is someone's own: a marker in it (theirs,
                // or copied) says nothing, and isn't kept.
                const own = text.withoutMarker(t);
                const out = try refs.rewriteAll(arena, own, numbers, mentions);
                return images.rewriteIn(arena, out, .{ .context = context, .call = imageIn });
            }

            /// A URL of an image some forge has for an attachment here.
            fn imageIn(
                context: ?*const anyopaque,
                arena: Allocator,
                url: []const u8,
            ) Allocator.Error!?[]const u8 {
                _ = arena;
                const r: *const RefIn = @ptrCast(@alignCast(context.?));
                return imageHere(r.ctx, url);
            }

            /// A login there, as this repository's (the default's) people.
            fn mentionIn(
                context: ?*const anyopaque,
                arena: Allocator,
                login: []const u8,
            ) Allocator.Error!?[]const u8 {
                const r: *const RefIn = @ptrCast(@alignCast(context.?));
                return mentionTo(r.ctx, r.target, defaultOf(r.ctx.self), arena, login);
            }

            fn map(
                context: ?*const anyopaque,
                arena: Allocator,
                n: u64,
            ) Allocator.Error!?refs.Target {
                const r: *const RefIn = @ptrCast(@alignCast(context.?));
                const forge = r.ctx.self.targets[r.target].forge.repository();
                // `#n` here is the default mirror's number (forge IDs).
                const default = defaultRepository(r.ctx.self) orelse
                    return .{ .text = try exporter.issueUrl(arena, forge, n) };
                if (default.eql(forge)) return .{ .number = n };
                for (r.ctx.hub) |h| if (numberOn(r.ctx, r.target, h) == n) {
                    for (h.provider_ids) |pid| if (default.numberOf(pid)) |num|
                        return .{ .number = num };
                    break;
                };
                return .{ .text = try exporter.issueUrl(arena, forge, n) };
            }
        };

        /// A forge's milestone for `issue`: the open catalog milestone that
        /// has that title there (`v2 (2)` for a second `v2`, milestones.zig);
        /// else as `--milestone` takes a name: the one open catalog
        /// milestone with it, linked; else the name as text, dropping a link
        /// to another one. "" takes it off.
        fn milestoneHere(
            ctx: *const Ctx,
            target: usize,
            issue: HubIssue,
            name: []const u8,
        ) Error!repo_mod.MilestoneEdit {
            const cat = milestone_mod.Catalog(B).fromRepo(ctx.self.repo);
            const linked = issue.milestone_id != null;
            if (name.len > 0) for (ctx.states[target].milestones.items) |m| {
                if (!std.mem.eql(u8, m.title, name)) continue;
                const here = (try cat.find(ctx.arena, m.uuid)) orelse break;
                if (here.status == .open) return .linked(here.id);
                break;
            };
            return switch (try cat.choose(ctx.arena, .{ .name = name, .current = issue })) {
                .ok => |chosen| chosen.edit() orelse .named(name),
                // A completed or retired one takes no open issue.
                .refused => .{ .text = name, .link = if (linked) .none else .keep },
            };
        }

        fn defaultOf(self: *const Self) ?usize {
            for (self.targets, 0..) |t, n| if (t.is_default) return n;
            return null;
        }

        /// The configured default also supplies the hub's numbers when a
        /// run selects only other mirrors. No default: keep source URLs.
        fn defaultRepository(self: *const Self) ?ic.Repository {
            if (self.config) |cfg| {
                const m = cfg.defaultMirror() orelse return null;
                return m.repository() catch null;
            }
            const i = defaultOf(self) orelse return null;
            return self.targets[i].forge.repository();
        }

        /// `@login` of `from`'s forge, for `to`'s: the person's login there,
        /// else plain text naming the forge, so nobody else is pinged.
        fn mentionTo(
            ctx: *const Ctx,
            from: usize,
            to: ?usize,
            arena: Allocator,
            login: []const u8,
        ) Allocator.Error!?[]const u8 {
            const dest = to orelse return null;
            if (from == dest) return null;
            const targets = ctx.self.targets;
            if (ctx.self.config) |c| if (c.personOn(targets[from].name, login)) |p| {
                if (p.loginOn(targets[dest].name)) |l|
                    return try std.fmt.allocPrint(arena, "@{s}", .{l});
            };
            const forge = targets[from].forge.repository().siteName();
            return try std.fmt.allocPrint(arena, "{s} ({s})", .{ login, forge });
        }

        /// For the push to `target`: from the default's logins to its.
        fn imageHere(ctx: *const Ctx, url: []const u8) ?[]const u8 {
            for (ctx.states) |*st| if (st.imageOf(url)) |u| return u;
            return null;
        }

        /// An attachment's URL on target `i`: uploaded, else in the
        /// repository's LFS there when the run's git remote is that
        /// repository, else none (a note).
        const ImageOut = struct {
            ctx: *const Ctx,
            target: usize,

            fn call(
                context: ?*const anyopaque,
                arena: Allocator,
                uuid: []const u8,
            ) Allocator.Error!?[]const u8 {
                const m: *const ImageOut = @ptrCast(@alignCast(context.?));
                const ctx = m.ctx;
                if (ctx.states[m.target].imageUrl(uuid)) |u| return u;
                if (!ctx.lfs_link[m.target]) return null;
                const at = ctx.attachment_of.get(uuid) orelse return null;
                const ref = try attachments_mod.refName(arena, at.issue);
                const tip = (ctx.self.repo.backend.resolveRef(ref) catch null) orelse return null;
                const r = ctx.self.targets[m.target].forge.repository();
                const file = try std.fmt.allocPrint(arena, "{s}.{s}", .{
                    uuid, at.media.extension(),
                });
                return try switch (r.forge) {
                    .github => std.fmt.allocPrint(arena, "https://{s}/{s}/{s}/raw/{f}/{s}", .{
                        r.host, r.owner, r.name, tip, file,
                    }),
                    .gitea, .forgejo => std.fmt.allocPrint(
                        arena,
                        "https://{s}/{s}/{s}/media/commit/{f}/{s}",
                        .{ r.host, r.owner, r.name, tip, file },
                    ),
                };
            }
        };

        const AttachmentAt = struct {
            issue: []const u8,
            media: @FieldType(issue_model.Attachment, "media"),
        };

        fn indexAttachments(ctx: *Ctx) Allocator.Error!void {
            ctx.attachment_of = .empty;
            for (ctx.hub) |h| for (h.attachments) |a| {
                try ctx.attachment_of.put(ctx.arena, a.id, .{ .issue = h.id, .media = a.media });
            };
        }

        /// The mirrors' git remote is this forge's repository: the
        /// attachments' LFS objects are there after the run's sync.
        fn lfsThere(self: *const Self, arena: Allocator, r: ic.Repository) bool {
            const remote = self.remote orelse return false;
            const url = (import_cli.remoteUrl(arena, self.repo.backend, remote) catch null) orelse
                return false;
            const want = std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{
                r.host, r.owner, r.name,
            }) catch return false;
            var u = std.mem.trimEnd(u8, url, "/");
            if (std.mem.endsWith(u8, u, ".git")) u = u[0 .. u.len - 4];
            u = u[0..u.len];
            // https://host/o/r, git@host:o/r, ssh://git@host/o/r
            const colon = std.mem.replaceOwned(u8, arena, u, ":", "/") catch return false;
            return std.ascii.endsWithIgnoreCase(colon, want);
        }

        const MentionOut = struct {
            ctx: *const Ctx,
            target: usize,

            fn call(
                context: ?*const anyopaque,
                arena: Allocator,
                login: []const u8,
            ) Allocator.Error!?[]const u8 {
                const m: *const MentionOut = @ptrCast(@alignCast(context.?));
                const from = defaultOf(m.ctx.self) orelse return null;
                return mentionTo(m.ctx, from, m.target, arena, login);
            }
        };

        fn refIn(ctx: *const Ctx, target: usize, t: []const u8) Allocator.Error![]const u8 {
            var r: RefIn = .{ .ctx = ctx, .target = target };
            return RefIn.textIn(&r, ctx.arena, t);
        }

        /// A change of one issue on one forge, with who and when from the
        /// timeline: its latest event of that kind since the snapshot.
        const Attribution = struct {
            ctx: *Ctx,
            target: usize,
            uuid: []const u8,
            /// The issue's number there: its timeline, read once a change
            /// is to be put to someone (a full listing changes few).
            number: u64,
            read: ?[]const ic.Event = null,
            since: i64 = 0,
            /// `Change.unseen` of its changes.
            unseen: bool = false,

            fn events(a: *Attribution) []const ic.Event {
                if (a.read == null) {
                    const forge = a.ctx.self.targets[a.target].forge;
                    a.read = forge.timeline(a.ctx.arena, a.number) catch &.{};
                }
                return a.read.?;
            }

            /// When a field was last changed there; null: never, as far as
            /// the timeline says.
            fn last(a: *Attribution, kind: ic.Event.Kind) ?i64 {
                var at: ?i64 = null;
                for (a.events()) |e| if (e.kind == kind) {
                    at = @max(at orelse e.time.seconds, e.time.seconds);
                };
                return at;
            }

            fn change(
                a: *Attribution,
                kind: ic.Event.Kind,
                fallback: ic.User,
                at: ?ic.Time,
                what: Change.What,
            ) Error!void {
                var actor = fallback;
                var time = if (at) |x| x.seconds else a.ctx.now;
                const list = a.events();
                var k = list.len;
                while (k > 0) {
                    k -= 1;
                    const e = list[k];
                    if (e.kind == kind and e.time.seconds > a.since) {
                        actor = e.actor;
                        time = e.time.seconds;
                        break;
                    }
                }
                try a.ctx.changes.append(a.ctx.arena, .{
                    .uuid = a.uuid,
                    .target = a.target,
                    .time = time,
                    .actor = actor,
                    .what = what,
                    .unseen = a.unseen,
                });
            }
        };

        const ReactComments = std.StringHashMapUnmanaged(std.ArrayList(u64));

        const Ctx = struct {
            self: *Self,
            arena: Allocator,
            options: Options,
            states: []state_mod.State,
            stores: []Store,
            budgets: []ic.WriteBudget,
            imports: []Import,
            pulled: []Pulled,
            hub: []HubIssue,
            changes: std.ArrayList(Change) = .empty,
            /// Issues a pull linked or changed, for scoped runs.
            touched: []std.StringHashMapUnmanaged(void),
            /// What the forge actually showed, before applying hub changes.
            observed: []std.StringHashMapUnmanaged(state_mod.Issue),
            /// Per target, numbers there this run imports.
            incoming: []std.AutoHashMapUnmanaged(u64, void),
            /// Per target, every issue there, by number.
            remotes: []std.AutoHashMapUnmanaged(u64, ic.Issue),
            /// Per target, issues this run imported from there: number → uuid.
            imported: []std.AutoHashMapUnmanaged(u64, []const u8),
            /// Pulled already, this run.
            done: []bool,
            /// Per target, the account the mirror writes as there.
            me: []ic.User = &.{},
            /// Per target: list only what changed since then (forge time,
            /// `Query.since`); null: every issue, and deletes are looked for.
            since: []?i64 = &.{},
            /// Per target: a change pulled from there was held or failed
            /// here, so its listing time stays and the next run sees it
            /// again.
            unsettled: []bool = &.{},
            /// While a pull is held or fails, do not overwrite it on that forge.
            held_ids: []std.StringHashMapUnmanaged(void),
            /// Per target, in a dry run: copies its pull would link.
            would_link: []std.StringHashMapUnmanaged(u64),
            /// A stopped export must not mutate that forge in later phases.
            export_stopped: []bool,
            /// Per target: deletes made here held, more than `max_deletes`.
            hub_deletes_held: []bool = &.{},
            /// Per target, where it was migrated from.
            original: []?[]const u8,
            /// Per target, comments whose reactions to read: issue uuid →
            /// comment IDs there.
            react_comments: []ReactComments,
            /// Per target, issues the pull looked at closely.
            examined: []std.StringHashMapUnmanaged(void),
            now: i64,
            failures: std.ArrayList(Failure) = .empty,
            links: std.ArrayList(LinkWrite) = .empty,
            planned: std.ArrayList(Planned) = .empty,
            /// Uploads that failed this run ("<target> <attachment>"): not
            /// tried again in its next push pass.
            upload_failed: std.StringHashMapUnmanaged(void) = .empty,
            label_map: labels_mod.Map,
            /// Per target and issue (`editorOf`).
            editors: std.AutoHashMapUnmanaged(u64, ?[]const ic.Editor) = .empty,
            /// Per target: link attachments in its LFS (`ImageOut`).
            lfs_link: []bool,
            attachment_of: std.StringHashMapUnmanaged(AttachmentAt) = .empty,
            /// Catalog milestones' names by ID.
            milestone_names: std.StringHashMapUnmanaged([]const u8) = .empty,
            /// With `Options.only`, the issues here the run is about; null:
            /// every issue.
            scope: ?std.StringHashMapUnmanaged(void) = null,
            /// With `Options.only`, per target: numbers there linked to no
            /// issue here, read too (opened there).
            unlinked: []std.ArrayList(u64) = &.{},

            fn canWrite(ctx: *const Ctx, i: usize, h: HubIssue) bool {
                return !ctx.export_stopped[i] and !h.deleted and !h.has_local_only and
                    !ctx.held_ids[i].contains(h.id);
            }

            fn inScope(ctx: *const Ctx, uuid: []const u8) bool {
                const s = ctx.scope orelse return true;
                return s.contains(uuid);
            }

            /// Its title on forge `target`, which may differ from its name
            /// (milestones.zig).
            fn milestoneOf(ctx: *const Ctx, target: usize, issue: HubIssue) ?[]const u8 {
                if (issue.milestone_id) |id| {
                    for (ctx.states[target].milestones.items) |m| {
                        if (std.mem.eql(u8, m.uuid, id)) return m.title;
                    }
                    if (ctx.milestone_names.get(id)) |n| return n;
                }
                return issue.milestone;
            }
        };

        /// One run: pull every forge, apply, push. Each mirror's state
        /// ref gets one commit for it, none when nothing changed.
        pub fn run(self: *Self, arena: Allocator, options: Options) Error!Result {
            const since = try arena.alloc(?Oid, self.targets.len);
            for (self.targets, since) |t, *s| {
                var store = try Store.init(self.repo.backend, t.name);
                s.* = try self.repo.backend.resolveRef(try store.refName(arena));
            }
            const result = try self.steps(arena, options);
            if (!options.dry_run) for (self.targets, since) |t, s| {
                var store = try Store.init(self.repo.backend, t.name);
                const who = try self.repo.identity(arena, null);
                store.squash(arena, s, who, try std.fmt.allocPrint(arena, "Mirror run, {s}", .{
                    t.name,
                })) catch |err| switch (err) {
                    // Another run meanwhile: its commits stay as they are.
                    error.RefConflict => {},
                    else => |e| return e,
                };
            };
            return result;
        }

        fn steps(self: *Self, arena: Allocator, options: Options) Error!Result {
            const n = self.targets.len;
            var ctx: Ctx = .{
                .self = self,
                .arena = arena,
                .options = options,
                .states = try arena.alloc(state_mod.State, n),
                .stores = try arena.alloc(Store, n),
                .budgets = try arena.alloc(ic.WriteBudget, n),
                .imports = try arena.alloc(Import, n),
                .pulled = try arena.alloc(Pulled, n),
                .hub = try self.repo.loadAll(arena),
                .touched = try arena.alloc(std.StringHashMapUnmanaged(void), n),
                .observed = try arena.alloc(std.StringHashMapUnmanaged(state_mod.Issue), n),
                .held_ids = try arena.alloc(std.StringHashMapUnmanaged(void), n),
                .would_link = try arena.alloc(std.StringHashMapUnmanaged(u64), n),
                .export_stopped = try arena.alloc(bool, n),
                .incoming = try arena.alloc(std.AutoHashMapUnmanaged(u64, void), n),
                .remotes = try arena.alloc(std.AutoHashMapUnmanaged(u64, ic.Issue), n),
                .imported = try arena.alloc(std.AutoHashMapUnmanaged(u64, []const u8), n),
                .done = try arena.alloc(bool, n),
                .original = try arena.alloc(?[]const u8, n),
                .react_comments = try arena.alloc(ReactComments, n),
                .examined = try arena.alloc(std.StringHashMapUnmanaged(void), n),
                .now = (try self.repo.identity(arena, null)).committer.time,
                .label_map = self.labelMap(),
                .lfs_link = try arena.alloc(bool, n),
            };
            defer forgetPrefetched(&ctx);
            for (self.targets, ctx.lfs_link) |t, *l| {
                l.* = self.lfsThere(arena, t.forge.repository());
            }
            var result: Result = .{ .pulled = ctx.pulled, .pushed = &.{} };
            for (self.targets, 0..) |t, i| {
                ctx.stores[i] = try Store.init(self.repo.backend, t.name);
                if (try ctx.stores[i].load(arena, null)) |saved| {
                    if (!saved.matches(t.forge.repository())) return error.InvalidValue;
                    ctx.states[i] = saved;
                } else ctx.states[i] = try adoptExport(self, arena, t);
                ctx.imports[i] = .init(self.repo, t.forge);
                ctx.imports[i].people = self.config;
                ctx.imports[i].mirror_name = t.name;
                const ri = try arena.create(RefIn);
                ri.* = .{ .ctx = &ctx, .target = i };
                ctx.imports[i].text_in = .{ .context = ri, .call = RefIn.textIn };
                ctx.imports[i].label_map = ctx.label_map;
                ctx.pulled[i] = .{ .target = t.name };
                ctx.touched[i] = .empty;
                ctx.observed[i] = .empty;
                ctx.held_ids[i] = .empty;
                ctx.would_link[i] = .empty;
                ctx.export_stopped[i] = false;
                ctx.incoming[i] = .empty;
                ctx.remotes[i] = .empty;
                ctx.imported[i] = .empty;
                ctx.done[i] = false;
                ctx.original[i] = null;
                ctx.react_comments[i] = .empty;
                ctx.examined[i] = .empty;
            }

            if (options.only.len > 0) {
                ctx.options.only = try unseen(&ctx, &result);
                // None left: the run's issues are done, not every issue.
                if (ctx.options.only.len == 0) return result;
            }
            for (self.targets, ctx.budgets) |t, *budget| {
                budget.* = .{ .limit = options.max_writes };
                if (comptime ic.WriteBudget.countsRequests(F)) t.forge.setWriteBudget(budget);
            }
            defer if (comptime ic.WriteBudget.countsRequests(F)) for (self.targets) |t| {
                t.forge.setWriteBudget(null);
            };
            // The first reads on every forge at once: a run with nothing to
            // do waits for the network once, not four times.
            if (comptime @hasDecl(F, "prefetch")) if (options.only.len == 0) {
                for (self.targets, 0..) |t, i| t.forge.prefetch(arena, &.{
                    .repo, .user, .milestones, .{ .issues = sinceOf(&ctx, i) },
                }) catch {};
            };
            // With dry_run: the milestone writes it would make (`planned`).
            try syncMilestones(&ctx);
            result.milestones_linked = try linkMilestones(&ctx);
            for (try milestone_mod.Catalog(B).fromRepo(self.repo).list(arena)) |m| {
                try ctx.milestone_names.put(arena, m.id, m.name);
            }
            if (options.only.len > 0) try scopeOf(&ctx);
            ctx.since = try arena.alloc(?i64, n);
            for (ctx.since, 0..) |*s, i| s.* = sinceOf(&ctx, i);
            ctx.unsettled = try arena.alloc(bool, n);
            @memset(ctx.unsettled, false);
            ctx.me = try arena.alloc(ic.User, n);
            for (ctx.me) |*m| m.* = .{ .login = "" };

            // List every forge, then pull them (a migration's source before
            // its copy), then apply them all in time order.
            for (0..n) |i| {
                listTarget(&ctx, i) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try stopBy(&ctx, &result, i, err);
                    break;
                };
            }
            if (result.stopped == null and ctx.scope != null) {
                readSources(&ctx) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    result.stopped = err;
                };
            }
            if (result.stopped == null) for (0..2) |round| for (0..n) |i| {
                const copy = migratedFromTarget(&ctx, i) != null;
                if ((round == 0) == copy or ctx.done[i]) continue;
                pullTarget(&ctx, i) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try stopBy(&ctx, &result, i, err);
                    break;
                };
                ctx.done[i] = true;
            };
            // Hidden comments: a full listing looks at them (hiding one
            // moves no issue's update time).
            if (result.stopped == null and ctx.scope == null) for (0..n) |i| {
                if (ctx.since[i] != null) continue;
                pullHidden(&ctx, i) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try failure(&ctx, i, null, err);
                };
            };
            // What the pull imported or linked is the run's too.
            if (ctx.scope) |*sc| for (ctx.touched, ctx.imported) |t, im| {
                var ti = t.keyIterator();
                while (ti.next()) |u| try sc.put(arena, u.*, {});
                var ii = im.valueIterator();
                while (ii.next()) |u| try sc.put(arena, u.*, {});
            };
            if (result.stopped == null) {
                result.held = try apply(&ctx);
                if (!options.dry_run) for (self.targets, 0..) |t, i| {
                    const st = &ctx.states[i];
                    try notePeople(&ctx, i);
                    var it = ctx.observed[i].iterator();
                    while (it.next()) |e| {
                        if (ctx.held_ids[i].contains(e.key_ptr.*)) continue;
                        try st.put(arena, e.value_ptr.*);
                    }
                    st.last_run = ctx.now;
                    if (ctx.scope == null and !ctx.unsettled[i]) {
                        st.listed = ctx.now;
                        if (ctx.since[i] == null) {
                            st.full = ctx.now;
                            st.relist = false;
                        }
                    }
                    const r = t.forge.repository();
                    // As spelled now; a run that changed the spelling listed
                    // everything (`sinceOf`).
                    const relisted = ctx.scope == null and !ctx.unsettled[i];
                    if (st.url.len == 0 or (relisted and !sameSpelling(st, r))) {
                        st.url = try std.fmt.allocPrint(arena, "{f}", .{r});
                        st.host = r.host;
                    }
                    const who = try self.repo.identity(arena, null);
                    const msg = try std.fmt.allocPrint(arena, "Mirror pull from {s}\n", .{t.name});
                    try ctx.stores[i].save(arena, st, who, msg);
                };
            }

            // Images there become attachments here, before the push.
            // With dry_run: the images it would take in (`planned`).
            if (result.stopped == null) try imagesIn(&ctx);
            ctx.hub = try self.repo.loadAll(arena);
            try indexAttachments(&ctx);
            if (result.stopped == null) {
                const hub_held = try holdHubDeletes(&ctx);
                if (hub_held.len > 0) {
                    result.held = try std.mem.concat(arena, Held, &.{ result.held, hub_held });
                }
            }

            // Push. Copies made on a later forge add links to the headers on
            // the earlier ones, and uploaded images are linked only once
            // they are there: another pass then, which writes only those.
            const pushed = try arena.alloc(?exporter.Result, n);
            @memset(pushed, null);
            var pass: u8 = 0;
            while (result.stopped == null) : (pass += 1) {
                const created = try self.push(arena, &ctx, options, pushed, null);
                if (options.dry_run) {
                    _ = try imagesOut(&ctx);
                    break;
                }
                const uploaded = try imagesOut(&ctx);
                const again = (created > 0 and n > 1) or uploaded > 0;
                if (!again or pass == 2) break;
            }
            // With dry_run: the reaction writes it would send (`planned`).
            if (result.stopped == null) for (0..n) |i| {
                syncReactions(&ctx, i) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try failure(&ctx, i, null, err);
                };
            };
            // With dry_run: the relation writes it would send, nothing sent.
            if (result.stopped == null) try syncRelations(&ctx);
            if (result.stopped == null and !options.dry_run)
                try self.closeWaiting(arena, &ctx, options, pushed);
            const reports = try arena.alloc(exporter.Result, n);
            var len: usize = 0;
            for (pushed, ctx.budgets) |report, budget| {
                reports[len] = report orelse continue;
                reports[len].writes = budget.used;
                len += 1;
            }
            result.pushed = reports[0..len];
            result.failures = ctx.failures.items;
            result.links = ctx.links.items;
            result.planned = ctx.planned.items;
            return result;
        }

        // --- Images (84043eb).

        /// Images a forge hosts, linked from text here, become attachments
        /// of their issue, and the text links those.
        fn imagesIn(ctx: *Ctx) Error!void {
            const arena = ctx.arena;
            const repo = ctx.self.repo;
            const att = attachments_mod.Attachments(B).fromRepo(repo);
            // No git-lfs: links stay URLs. Asked once there is an image to
            // take in or link (a process of its own).
            var lfs: ?bool = null;
            const max = repo.limits.max_attachment_bytes;
            for (ctx.self.targets, 0..) |t, i| {
                const r = t.forge.repository();
                const st = &ctx.states[i];
                var wrote = false;
                for (try repo.loadAll(arena)) |h| {
                    if (h.deleted or numberOnState(st, r, h) == null) continue;
                    if (!ctx.inScope(h.id)) continue;
                    var texts: std.ArrayList([]const u8) = .empty;
                    try texts.append(arena, h.description);
                    for (h.comments) |c| if (c.kind == .comment and !c.deleted and !c.purged) {
                        try texts.append(arena, try c.currentText(arena));
                    };
                    var stop = false;
                    // Only a text with an image here, or a note, changes.
                    var relink = false;
                    for (texts.items) |x| for (try images.urls(arena, x)) |url| {
                        if (imageHere(ctx, url) != null) relink = true;
                        if (!images.ofForge(r, url) or imageHere(ctx, url) != null) continue;
                        if (st.refusedImage(url) or stop) continue;
                        if (!lfsReady(att, arena, &lfs)) return;
                        if (ctx.options.dry_run) {
                            try ctx.planned.append(arena, .{
                                .target = t.name,
                                .number = numberOnState(st, r, h),
                                .what = try std.fmt.allocPrint(
                                    arena,
                                    "its image {s}: an attachment here",
                                    .{url},
                                ),
                            });
                            continue;
                        }
                        const data = t.forge.download(arena, url, max) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            error.Rejected, error.NotFound => {
                                try st.refused_images.append(arena, try arena.dupe(u8, url));
                                wrote = true;
                                continue;
                            },
                            // Again next run.
                            else => {
                                stop = true;
                                continue;
                            },
                        };
                        const added = att.add(arena, h.id, .{
                            .files = &.{.{ .name = images.nameOf(url), .data = data }},
                        }, .{}) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => {
                                // Not an image this repository takes.
                                try st.refused_images.append(arena, try arena.dupe(u8, url));
                                wrote = true;
                                continue;
                            },
                        };
                        try st.images.append(arena, .{
                            .uuid = added.ids[0],
                            .url = try arena.dupe(u8, url),
                        });
                        wrote = true;
                        relink = true;
                    };
                    if (!relink) for (texts.items) |x| {
                        if (images.hasNote(x)) relink = true;
                    };
                    if (relink and !ctx.options.dry_run) {
                        if (!lfsReady(att, arena, &lfs)) return;
                        try relinkTexts(ctx, h.id);
                    }
                }
                if (!wrote) continue;
                const who = try repo.identity(arena, null);
                try ctx.stores[i].save(arena, st, who, "Mirror images\n");
            }
        }

        fn lfsReady(att: anytype, arena: Allocator, known: *?bool) bool {
            if (known.* == null) known.* = if (att.ready(arena)) |_| true else |_| false;
            return known.*.?;
        }

        /// The issue's text with URLs of images here as attachment links.
        fn relinkTexts(ctx: *Ctx, uuid: []const u8) Error!void {
            const arena = ctx.arena;
            const repo = ctx.self.repo;
            const h = (try repo.find(arena, uuid)) orelse return;
            const in: images.In = .{ .context = ctx, .call = imageInCtx };
            const desc = try images.rewriteIn(arena, h.description, in);
            if (desc.ptr != h.description.ptr) {
                _ = try repo.edit(arena, uuid, .{ .description = desc }, .{});
            }
            for (h.comments) |c| {
                if (c.kind != .comment or c.deleted or c.purged) continue;
                const now = try c.currentText(arena);
                const new = try images.rewriteIn(arena, now, in);
                if (new.ptr == now.ptr) continue;
                _ = try repo.commentEvent(arena, uuid, .{
                    .target = c.oid,
                    .event = .edit,
                    .text = new,
                }, .{});
            }
        }

        fn imageInCtx(
            context: ?*const anyopaque,
            arena: Allocator,
            url: []const u8,
        ) Allocator.Error!?[]const u8 {
            _ = arena;
            const ctx: *const Ctx = @ptrCast(@alignCast(context.?));
            return imageHere(ctx, url);
        }

        /// Attachments the forges' text links and that can be uploaded
        /// there (Forgejo): uploaded, to the issue. Returns how many.
        fn imagesOut(ctx: *Ctx) Error!u32 {
            const arena = ctx.arena;
            const repo = ctx.self.repo;
            const att = attachments_mod.Attachments(B).fromRepo(repo);
            // git-lfs, asked once an attachment is to go.
            var lfs: ?bool = null;
            var count: u32 = 0;
            const hub = try repo.loadAll(arena);
            for (ctx.self.targets, 0..) |t, i| {
                var store = try Store.init(repo.backend, t.name);
                var st = (try store.load(arena, null)) orelse continue;
                const r = t.forge.repository();
                var made: u32 = 0;
                each: for (hub) |h| {
                    if (!ctx.canWrite(i, h) or !ctx.inScope(h.id)) continue;
                    const number = numberOnState(&st, r, h) orelse continue;
                    var wanted: std.ArrayList([]const u8) = .empty;
                    try wanted.appendSlice(arena, try images.attachments(arena, h.description));
                    for (h.comments) |c| if (c.kind == .comment and !c.deleted and !c.purged) {
                        const ids = try images.attachments(arena, try c.currentText(arena));
                        try wanted.appendSlice(arena, ids);
                    };
                    for (wanted.items) |id| {
                        if (st.imageUrl(id) != null) continue;
                        const tried = try std.fmt.allocPrint(arena, "{d} {s}", .{ i, id });
                        if (ctx.upload_failed.contains(tried)) continue;
                        const a = for (h.attachments) |x| {
                            if (std.mem.eql(u8, x.id, id)) break x;
                        } else continue;
                        if (!lfsReady(att, arena, &lfs)) return count;
                        const data = switch (att.read(arena, a) catch continue) {
                            .bytes => |b| b,
                            else => continue,
                        };
                        if (ctx.options.dry_run) {
                            // GitHub's API takes none: links or notes there.
                            if (r.forge == .github) break :each;
                            try ctx.planned.append(arena, .{
                                .target = t.name,
                                .number = number,
                                .what = try std.fmt.allocPrint(arena, "upload {s}", .{a.name}),
                            });
                            continue;
                        }
                        ic.WriteBudget.before(F, &ctx.budgets[i]) catch break :each;
                        // Named after a URL's last part (`<uuid>`), it has no
                        // extension, and Forgejo allows types by theirs.
                        const name = if (std.fs.path.extension(a.name).len > 0)
                            a.name
                        else
                            try std.fmt.allocPrint(arena, "{s}.{s}", .{
                                a.name, a.media.extension(),
                            });
                        const url = t.forge.uploadImage(arena, number, .{
                            .name = name,
                            .media_type = a.media.mediaType(),
                            .data = data,
                        }) catch |err| {
                            if (err == error.OutOfMemory) return error.OutOfMemory;
                            try ctx.upload_failed.put(arena, tried, {});
                            const refused = refusal(t.forge, err);
                            try ctx.failures.append(arena, .{
                                .target = t.name,
                                .number = number,
                                .err = err,
                                .problem = try arena.dupe(u8, t.forge.problem()),
                                .refused = refused,
                            });
                            // One it won't take (too large): the next goes.
                            if (refused) continue;
                            break :each;
                        } orelse break :each; // It can't: links or notes.
                        const entry: state_mod.Image = .{ .uuid = id, .url = url };
                        try st.images.append(arena, entry);
                        try ctx.states[i].images.append(arena, entry);
                        made += 1;
                    }
                }
                if (made == 0) continue;
                count += made;
                const who = try repo.identity(arena, null);
                store.save(arena, &st, who, "Mirror images\n") catch |e| switch (e) {
                    error.RefConflict => {},
                    else => |x| return x,
                };
            }
            return count;
        }

        /// Milestones first (4baf63b): the issues then name the same ones.
        fn syncMilestones(ctx: *Ctx) Error!void {
            const arena = ctx.arena;
            const S = milestones_mod.Sync(B, F);
            const ts = try arena.alloc(S.Target, ctx.self.targets.len);
            for (ctx.self.targets, ts, 0..) |t, *x, i| {
                x.* = .{
                    .name = t.name,
                    .forge = t.forge,
                    .state = &ctx.states[i],
                    .budget = &ctx.budgets[i],
                    .dry_run = ctx.options.dry_run,
                };
            }
            const out = try S.run(arena, ctx.self.repo, ts);
            for (out.failures) |f| try ctx.failures.append(arena, .{
                .target = ctx.self.targets[f.target].name,
                .number = null,
                .err = f.err,
                .problem = f.problem,
                .refused = f.refused,
            });
            for (out.planned.items) |p| try ctx.planned.append(arena, .{
                .target = ctx.self.targets[p.target].name,
                .what = p.what,
            });
            if (ctx.options.dry_run) return;
            for (ctx.self.targets, out.changed, 0..) |t, changed, i| {
                if (!changed) continue;
                const st = &ctx.states[i];
                const r = t.forge.repository();
                if (st.url.len == 0) {
                    st.url = try std.fmt.allocPrint(arena, "{f}", .{r});
                    st.host = r.host;
                }
                const who = try ctx.self.repo.identity(arena, null);
                try ctx.stores[i].save(arena, st, who, "Mirror milestones\n");
            }
            if (out.hub_writes > 0) ctx.hub = try ctx.self.repo.loadAll(arena);
        }

        /// Issues on a forge with a milestone that is a name only (an
        /// import's, before imports linked them, or upstream's), linked to
        /// the one open catalog milestone with that name, as `--milestone`
        /// would. A dry run counts them.
        fn linkMilestones(ctx: *Ctx) Error!u32 {
            const arena = ctx.arena;
            const cat = milestone_mod.Catalog(B).fromRepo(ctx.self.repo);
            var linked: u32 = 0;
            for (ctx.hub) |issue| {
                if (issue.deleted or issue.milestone_id != null) continue;
                if (issue.milestone_mode != null) continue;
                const name = issue.milestone orelse continue;
                if (name.len == 0) continue;
                const on_forge = for (0..ctx.self.targets.len) |i| {
                    if (numberOn(ctx, i, issue) != null) break true;
                } else false;
                if (!on_forge) continue;
                const id = switch (try cat.choose(arena, .{ .name = name, .current = issue })) {
                    .ok => |chosen| chosen.id orelse continue,
                    .refused => continue,
                };
                linked += 1;
                if (ctx.options.dry_run) continue;
                _ = try ctx.self.repo.edit(arena, issue.id, .{
                    .milestone = .linked(id),
                    .message = "Link milestone",
                }, .{});
            }
            if (linked > 0 and !ctx.options.dry_run) ctx.hub = try ctx.self.repo.loadAll(arena);
            return linked;
        }

        // --- Sub-issues and blockers (62bb7b7): a three-way merge per issue
        // against what the forge showed last (`state.Relations`). What
        // changed there comes here first, from every forge; then each forge
        // gets the hub's. Forgejo has no sub-issues: there a parent depends
        // on its child (decision 11), and those dependencies, the
        // snapshot's `children`, are never read back as blockers.

        const Sets = struct { blocked: []const u64, children: []const u64 };

        /// One forge's numbers for the hub's issues, and the hub's tree.
        const Numbering = struct {
            by_number: std.AutoArrayHashMapUnmanaged(u64, *const HubIssue) = .empty,
            by_uuid: std.StringHashMapUnmanaged(u64) = .empty,
            children: std.StringHashMapUnmanaged(std.ArrayList(u64)) = .empty,

            fn init(
                arena: Allocator,
                st: *const state_mod.State,
                r: ic.Repository,
                hub: []const HubIssue,
            ) Allocator.Error!Numbering {
                var m: Numbering = .{};
                for (hub) |*h| {
                    if (h.deleted) continue;
                    const n = numberOnState(st, r, h.*) orelse continue;
                    try m.by_number.put(arena, n, h);
                    try m.by_uuid.put(arena, h.id, n);
                }
                for (hub) |h| {
                    const p = h.parent orelse continue;
                    const n = m.by_uuid.get(h.id) orelse continue;
                    if (!m.by_uuid.contains(p)) continue;
                    const g = try m.children.getOrPut(arena, p);
                    if (!g.found_existing) g.value_ptr.* = .empty;
                    try g.value_ptr.append(arena, n);
                }
                return m;
            }

            /// What the hub says, in numbers there.
            fn want(m: *const Numbering, arena: Allocator, h: *const HubIssue) !Sets {
                var blocked: std.ArrayList(u64) = .empty;
                for (h.blocked_by) |u| if (m.by_uuid.get(u)) |n| try blocked.append(arena, n);
                const kids = if (m.children.get(h.id)) |l| l.items else &.{};
                return .{ .blocked = blocked.items, .children = kids };
            }
        };

        fn has(set: []const u64, n: u64) bool {
            return std.mem.findScalar(u64, set, n) != null;
        }

        fn syncRelations(ctx: *Ctx) Error!void {
            const arena = ctx.arena;
            const n = ctx.self.targets.len;
            const states = try arena.alloc(?state_mod.State, n);
            const stores = try arena.alloc(Store, n);
            const seen = try arena.alloc(std.AutoHashMapUnmanaged(u64, Sets), n);
            const hub = try ctx.self.repo.loadAll(arena);
            // In: what changed there, from every forge.
            for (ctx.self.targets, 0..) |t, i| {
                seen[i] = .empty;
                stores[i] = try Store.init(ctx.self.repo.backend, t.name);
                states[i] = try stores[i].load(arena, null);
                const st = if (states[i]) |*x| x else continue;
                const map: Numbering = try .init(arena, st, t.forge.repository(), hub);
                const github = t.forge.repository().forge == .github;
                var numbers: std.ArrayList(u64) = .empty;
                var reads: std.ArrayList(ic.Read) = .empty;
                var it = map.by_number.iterator();
                while (it.next()) |e| {
                    const number = e.key_ptr.*;
                    const snap = st.relationsOf(number);
                    const ri = ctx.remotes[i].get(number) orelse continue;
                    if (ctx.since[i] != null) if (snap) |x| {
                        const moved = if (ri.updated) |u| u.seconds != x.updated else true;
                        const counted = if (ri.relations) |c|
                            x.count == null or x.count.? != c
                        else
                            false;
                        if (!moved and !counted) continue;
                    };
                    try numbers.append(arena, number);
                    try reads.append(arena, .{ .blocked_by = number });
                    if (github) try reads.append(arena, .{ .children = number });
                }
                prefetch(ctx, i, reads.items);
                for (numbers.items) |number| {
                    const snap = st.relationsOf(number);
                    const h = map.by_number.get(number).?;
                    const s = readRelations(ctx, i, number, snap) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try failure(ctx, i, number, err);
                        break;
                    };
                    try seen[i].put(arena, number, s);
                    try relationsIn(ctx, i, &map, h, s, snap);
                }
            }
            // Out: the hub's, to every forge. A dry run's changes in are on
            // `hub` alone (`relationsIn`).
            const after = if (ctx.options.dry_run) hub else try ctx.self.repo.loadAll(arena);
            for (ctx.self.targets, 0..) |t, i| {
                const st = if (states[i]) |*x| x else continue;
                const map: Numbering = try .init(arena, st, t.forge.repository(), after);
                const wrote = try relationsOut(ctx, i, st, &map, &seen[i]);
                if (ctx.options.dry_run) continue;
                if (!wrote and seen[i].count() == 0) continue;
                const who = try ctx.self.repo.identity(arena, null);
                stores[i].save(arena, st, who, "Mirror relations\n") catch |e| switch (e) {
                    // Another run meanwhile: the next one looks again.
                    error.RefConflict => {},
                    else => |x| return x,
                };
            }
        }

        /// What target `i` failed at, in `failures` with its words.
        fn failure(ctx: *Ctx, i: usize, number: ?u64, err: anyerror) Allocator.Error!void {
            const t = ctx.self.targets[i];
            // The forge's words are of its own errors: one of this clone's
            // (a ref that moved) would get an earlier, unrelated answer. A
            // budget or a cancel can be the run's own: it says why itself.
            const own = err == error.WriteBudget or err == error.Canceled;
            const words = if (ic.isSourceError(err) and !own) t.forge.problem() else "";
            try ctx.failures.append(ctx.arena, .{
                .target = t.name,
                .number = number,
                .err = err,
                .problem = try ctx.arena.dupe(u8, words),
            });
        }

        fn readRelations(ctx: *Ctx, i: usize, number: u64, snap: ?*state_mod.Relations) !Sets {
            const arena = ctx.arena;
            const forge = ctx.self.targets[i].forge;
            const deps = try forge.blockedBy(arena, number);
            if (try forge.children(arena, number)) |kids|
                return .{ .blocked = deps, .children = kids };
            // Forgejo: the dependencies made for children are children.
            const made = if (snap) |x| x.children else &.{};
            var blocked: std.ArrayList(u64) = .empty;
            var kids: std.ArrayList(u64) = .empty;
            for (deps) |d| try (if (has(made, d)) &kids else &blocked).append(arena, d);
            return .{ .blocked = blocked.items, .children = kids.items };
        }

        /// Changes there since the snapshot, to the hub; with `dry_run`, to
        /// the loaded issues only, for the Out's preview.
        fn relationsIn(
            ctx: *Ctx,
            i: usize,
            map: *const Numbering,
            h: *const HubIssue,
            now: Sets,
            snap: ?*state_mod.Relations,
        ) Error!void {
            const arena = ctx.arena;
            const base: Sets = if (snap) |x|
                .{ .blocked = x.blocked_by, .children = x.children }
            else
                .{ .blocked = &.{}, .children = &.{} };
            var add: std.ArrayList([]const u8) = .empty;
            var remove: std.ArrayList([]const u8) = .empty;
            for (now.blocked) |b| if (!has(base.blocked, b)) {
                const o = map.by_number.get(b) orelse continue;
                if (!contains(h.blocked_by, o.id)) try add.append(arena, o.id);
            };
            // Forgejo: a dependency gone there was the blocker and the
            // child alike, whichever the snapshot had it as.
            const shared = ctx.self.targets[i].forge.repository().forge != .github;
            var unblocked: std.ArrayList(u64) = .empty;
            var orphaned: std.ArrayList(u64) = .empty;
            for (base.blocked) |b| if (!has(now.blocked, b)) {
                try unblocked.append(arena, b);
                if (shared and !has(now.children, b)) try orphaned.append(arena, b);
            };
            for (base.children) |c| if (!has(now.children, c)) {
                try orphaned.append(arena, c);
                if (shared and !has(now.blocked, c)) try unblocked.append(arena, c);
            };
            for (unblocked.items) |b| {
                const o = map.by_number.get(b) orelse continue;
                if (contains(h.blocked_by, o.id)) try remove.append(arena, o.id);
            }
            const dry = ctx.options.dry_run;
            if (add.items.len + remove.items.len > 0) if (dry) {
                var kept: std.ArrayList([]const u8) = .empty;
                for (h.blocked_by) |b| if (!contains(remove.items, b)) try kept.append(arena, b);
                try kept.appendSlice(arena, add.items);
                @constCast(h).blocked_by = kept.items;
            } else {
                const spec: repo_mod.EditSpec = .{
                    .add_blocked_by = add.items,
                    .remove_blocked_by = remove.items,
                };
                try hubEdit(ctx, i, h.id, spec);
            };
            for (now.children) |c| if (!has(base.children, c)) {
                const o = map.by_number.get(c) orelse continue;
                const same = if (o.parent) |p| std.mem.eql(u8, p, h.id) else false;
                if (same) continue;
                if (dry) @constCast(o).parent = h.id else try hubEdit(ctx, i, o.id, .{
                    .parent = .{ .set = h.id },
                });
            };
            for (orphaned.items) |c| {
                const o = map.by_number.get(c) orelse continue;
                const same = if (o.parent) |p| std.mem.eql(u8, p, h.id) else false;
                if (!same) continue;
                if (dry) @constCast(o).parent = null else try hubEdit(ctx, i, o.id, .{
                    .parent = .clear,
                });
            }
        }

        /// A change from a forge the hub may refuse (a cycle, say): then
        /// it stays as it is here, and the push writes the hub's back.
        fn hubEdit(ctx: *Ctx, i: usize, uuid: []const u8, spec: repo_mod.EditSpec) Error!void {
            _ = i;
            _ = ctx.self.repo.edit(ctx.arena, uuid, spec, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {},
            };
        }

        const Write = struct { kind: @FieldType(ic.Link, "kind"), number: u64, other: u64 };

        /// Forgejo: one dependency is a blocker and a child alike, so one
        /// there is the hub's either way. A child where the hub has that
        /// child (a blocker imported, parented here since), else a blocker
        /// where the hub has that blocker, else as it was. `moved`: not as
        /// it was, for the snapshot.
        fn asWanted(arena: Allocator, have: Sets, want: Sets, moved: *bool) !Sets {
            var blocked: std.ArrayList(u64) = .empty;
            var kids: std.ArrayList(u64) = .empty;
            for ([_][]const u64{ have.blocked, have.children }, 0..) |set, k| for (set) |o| {
                const child = if (has(want.children, o))
                    true
                else if (has(want.blocked, o)) false else k == 1;
                if (child != (k == 1)) moved.* = true;
                try (if (child) &kids else &blocked).append(arena, o);
            };
            return .{ .blocked = blocked.items, .children = kids.items };
        }

        /// The hub's to forge `i`: removals first (a child moving to
        /// another parent leaves the old one first), then additions. With
        /// `dry_run`, listed in `links` and not sent. True: the snapshot
        /// changed.
        fn relationsOut(
            ctx: *Ctx,
            i: usize,
            st: *state_mod.State,
            map: *const Numbering,
            seen: *std.AutoHashMapUnmanaged(u64, Sets),
        ) Error!bool {
            const arena = ctx.arena;
            const t = ctx.self.targets[i];
            const forge = t.forge;
            const dry = ctx.options.dry_run;
            // Without sub-issues, children and blockers share dependencies.
            const shared = forge.repository().forge != .github;
            var removes: std.ArrayList(Write) = .empty;
            var adds: std.ArrayList(Write) = .empty;
            var result: std.AutoArrayHashMapUnmanaged(u64, Sets) = .empty;
            var moved = false;
            var it = map.by_number.iterator();
            while (it.next()) |e| {
                const number = e.key_ptr.*;
                const h = e.value_ptr.*;
                if (!ctx.canWrite(i, h.*) or !ctx.inScope(h.id)) continue;
                const want = try map.want(arena, h);
                const read: Sets = if (seen.get(number)) |x| x else if (st.relationsOf(number)) |x|
                    .{ .blocked = x.blocked_by, .children = x.children }
                else blk: {
                    // Never read there (not listed since it was made, a
                    // listing of changes): read now what the hub wants.
                    if (want.blocked.len == 0 and want.children.len == 0) continue;
                    const now = readRelations(ctx, i, number, null) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try failure(ctx, i, number, err);
                        continue;
                    };
                    try seen.put(arena, number, now);
                    break :blk now;
                };
                const have = if (shared) try asWanted(arena, read, want, &moved) else read;
                try result.put(arena, number, have);
                inline for (.{ .blocked_by, .child }) |kind| {
                    const w = if (kind == .blocked_by) want.blocked else want.children;
                    const hv = if (kind == .blocked_by) have.blocked else have.children;
                    for (w) |o| if (!has(hv, o)) {
                        const other = map.by_number.get(o) orelse continue;
                        if (!ctx.canWrite(i, other.*)) continue;
                        // Forgejo: a parent's dependency on its child is
                        // the one dependency for both.
                        if (shared and kind == .blocked_by and has(want.children, o)) continue;
                        try adds.append(arena, .{ .kind = kind, .number = number, .other = o });
                    };
                    // Only what links issues here: the rest isn't ours.
                    for (hv) |o| if (!has(w, o)) {
                        const other = map.by_number.get(o) orelse continue;
                        if (!ctx.canWrite(i, other.*)) continue;
                        try removes.append(arena, .{ .kind = kind, .number = number, .other = o });
                    };
                }
            }
            var wrote = false;
            for ([_][]const Write{ removes.items, adds.items }, 0..) |list, pass| for (list) |w| {
                const add = pass == 1;
                const l: LinkWrite = .{
                    .target = t.name,
                    .number = w.number,
                    .other = w.other,
                    .kind = w.kind,
                    .add = add,
                };
                if (dry) {
                    try ctx.links.append(arena, l);
                    continue;
                }
                ic.WriteBudget.before(F, &ctx.budgets[i]) catch |err| {
                    try failure(ctx, i, w.number, err);
                    break;
                };
                const sent = forge.link(arena, .{
                    .kind = w.kind,
                    .number = w.number,
                    .other = w.other,
                    .other_id = forgeId(ctx, i, st, w.other),
                }, add);
                if (sent) |_| {} else |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    const problem = try arena.dupe(u8, forge.problem());
                    const there = try linkThere(ctx, i, w, add, err);
                    if (there != .done) {
                        try ctx.failures.append(arena, .{
                            .target = t.name,
                            .number = w.number,
                            .err = err,
                            .problem = problem,
                            // Its no to this link, read there; not an outage.
                            .refused = there == .refused,
                        });
                        // Down (no answer to the read), or the token's: the
                        // rest waits. Gone there (the issue, or the other):
                        // the next run lists all, and takes the delete in.
                        if (there == .unread) break;
                        if (there == .gone or err == error.NotFound) {
                            st.relistAll();
                            moved = true;
                        }
                        continue;
                    }
                }
                try ctx.links.append(arena, l);
                wrote = true;
                const r = result.getPtr(w.number).?;
                const set = if (w.kind == .blocked_by) &r.blocked else &r.children;
                var kept: std.ArrayList(u64) = .empty;
                for (set.*) |o| if (o != w.other) try kept.append(arena, o);
                if (add) try kept.append(arena, w.other);
                set.* = kept.items;
            };
            var ri = result.iterator();
            while (ri.next()) |e| {
                const number = e.key_ptr.*;
                const old = st.relationsOf(number);
                const looked = seen.contains(number);
                const remote = ctx.remotes[i].get(number);
                try st.putRelations(arena, .{
                    .number = number,
                    .updated = if (looked) updatedOf(remote) else old.?.updated,
                    .count = if (looked) if (remote) |x| x.relations else null else old.?.count,
                    .blocked_by = e.value_ptr.blocked,
                    .children = e.value_ptr.children,
                });
            }
            return wrote or moved;
        }

        /// A link write the forge refused may be done already: Forgejo
        /// answers 500 to a dependency it has and to removing one it
        /// hasn't, GitHub 422 to a link it has, 404 to removing a sub-issue
        /// it hasn't. Read it there: done, refused (read, not as asked),
        /// gone (the issue there isn't, or can't be read: its own failure),
        /// or unread (no answer: down, the token's, a login or the network).
        fn linkThere(ctx: *Ctx, i: usize, w: Write, add: bool, err: anyerror) Error!LinkThere {
            const forge = ctx.self.targets[i].forge;
            switch (err) {
                error.Rejected, error.BadResponse, error.NotFound => {},
                error.Forbidden => if (exporter.tokenRefused(forge.problem())) return .unread,
                else => return .unread,
            }
            const now = blk: {
                if (w.kind == .child) {
                    const kids = forge.children(ctx.arena, w.number) catch |e| return unread(e);
                    if (kids) |k| break :blk k;
                }
                break :blk forge.blockedBy(ctx.arena, w.number) catch |e| return unread(e);
            };
            return if (has(now, w.other) == add) .done else .refused;
        }

        const LinkThere = enum { done, refused, gone, unread };

        /// The forge's no to one item (422, 404, 403), not a login, a
        /// network or a limit, nor a 5xx (a forge down), nor a 403 that
        /// is the token's (`exporter.tokenRefused`).
        fn refusal(forge: *F, err: anyerror) bool {
            return switch (err) {
                error.Rejected, error.NotFound => true,
                error.Forbidden => !exporter.tokenRefused(forge.problem()),
                else => false,
            };
        }

        fn unread(err: anyerror) Allocator.Error!LinkThere {
            return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.NotFound, error.Forbidden => .gone,
                else => .unread,
            };
        }

        fn updatedOf(remote: ?ic.Issue) i64 {
            const r = remote orelse return 0;
            return if (r.updated) |u| u.seconds else 0;
        }

        fn forgeId(ctx: *const Ctx, i: usize, st: *const state_mod.State, number: u64) ?u64 {
            if (ctx.remotes[i].get(number)) |x| if (x.id) |id| return id;
            for (st.issues.items) |x| if (x.number == number) return x.id;
            return null;
        }

        // --- Reactions (0cdf957): each person's reactions on a forge are
        // theirs here; on a forge, the sync account shows an emoji where
        // someone not there reacted with it. Counts can't be mirrored.

        fn syncReactions(ctx: *Ctx, i: usize) Error!void {
            const arena = ctx.arena;
            const t = ctx.self.targets[i];
            var store = try Store.init(ctx.self.repo.backend, t.name);
            var st = (try store.load(arena, null)) orelse return;
            const account: ic.User = t.forge.me(arena) catch |err| switch (err) {
                // The account the push learned, or none yet: then the
                // reactions wait for a run that knows its own there.
                error.Forbidden => st.account orelse return,
                else => return err,
            };
            if (account.login.len == 0) return;
            const hub = try ctx.self.repo.loadAll(arena);
            var wrote = false;
            var todo: std.ArrayList(struct {
                h: HubIssue,
                number: u64,
                snap: *state_mod.Issue,
                comments: ?std.ArrayList(u64),
                hub_print: state_mod.Fingerprint,
            }) = .empty;
            var reads: std.ArrayList(ic.Read) = .empty;
            for (hub) |h| {
                if (!ctx.canWrite(i, h) or !ctx.inScope(h.id)) continue;
                const number = numberOnState(&st, t.forge.repository(), h) orelse continue;
                const snap = st.findPtr(h.id) orelse continue;
                const remote = ctx.remotes[i].get(number);
                const total_moved = if (remote) |r| if (r.reactions) |n|
                    snap.reaction_total == null or snap.reaction_total.? != n
                else
                    ctx.examined[i].contains(h.id) else false;
                // Any there (the account's own too) is looked at every run.
                const any_there = if (remote) |r| (r.reactions orelse 0) > 0 else false;
                const has_hub = h.reactions.len > 0 or any_there;
                const comments = ctx.react_comments[i].get(h.id);
                const nothing = !total_moved and !has_hub and snap.reactions.len == 0;
                if (nothing and comments == null) continue;
                // Not listed this run (a listing of changes), the pull
                // flagged nothing, the hub's the same as last synced: the
                // forge's wait for the next full listing.
                const hub_print = try reactionsPrint(arena, h.reactions);
                const same_here = if (snap.hub_reactions) |x|
                    std.mem.eql(u8, &x, &hub_print)
                else
                    false;
                if (remote == null and ctx.since[i] != null and comments == null and same_here and
                    !ctx.examined[i].contains(h.id)) continue;
                try todo.append(arena, .{
                    .h = h,
                    .number = number,
                    .snap = snap,
                    .comments = comments,
                    .hub_print = hub_print,
                });
                // What `syncIssueReactions` reads, but for comments only
                // the hub's reactions name: read then.
                try reads.append(arena, .{ .reactions = .{ .number = number } });
                for (snap.reactions) |sr| if (sr.comment != 0) {
                    const c = sr.comment;
                    try reads.append(arena, .{ .reactions = .{ .number = number, .comment = c } });
                };
                if (comments) |x| for (x.items) |c| {
                    try reads.append(arena, .{ .reactions = .{ .number = number, .comment = c } });
                };
            }
            prefetch(ctx, i, reads.items);
            for (todo.items) |w| {
                const h = w.h;
                const number = w.number;
                const snap = w.snap;
                const comments = w.comments;
                const hub_print = w.hub_print;
                const remote = ctx.remotes[i].get(number);
                // One issue's failure is its own; the next run tries it
                // again. The budget, a rate limit, the network end them.
                syncIssueReactions(ctx, i, h, number, snap, account, comments) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    if (refusal(t.forge, err)) {
                        try ctx.failures.append(arena, .{
                            .target = t.name,
                            .number = number,
                            .err = err,
                            .problem = try arena.dupe(u8, t.forge.problem()),
                            .refused = true,
                        });
                        continue;
                    }
                    try failure(ctx, i, number, err);
                    break;
                };
                snap.hub_reactions = hub_print;
                if (remote) |r| snap.reaction_total = r.reactions;
                wrote = true;
            }
            if (!wrote or ctx.options.dry_run) return;
            const who = try ctx.self.repo.identity(arena, null);
            store.save(arena, &st, who, "Mirror reactions\n") catch |e| switch (e) {
                // Another run meanwhile: the next one sees them again.
                error.RefConflict => {},
                else => |x| return x,
            };
        }

        fn numberOnState(st: *const state_mod.State, r: ic.Repository, h: HubIssue) ?u64 {
            for (h.provider_ids) |pid| if (r.numberOf(pid)) |n| {
                if (!st.isGone(n)) return n;
            };
            return null;
        }

        /// The hub's reactions on an issue and its comments, as a
        /// fingerprint: the same reactions, in any order, the same print.
        fn reactionsPrint(
            arena: Allocator,
            reactions: []const issue_model.Reaction,
        ) Allocator.Error!state_mod.Fingerprint {
            var lines: std.ArrayList([]const u8) = .empty;
            for (reactions) |r| for (r.users) |u| {
                const hex = if (r.target) |t| t.hex() else null;
                const target = if (hex) |*x| x.slice() else "-";
                try lines.append(arena, try std.fmt.allocPrint(arena, "{s} {s} {s}", .{
                    target, r.emoji, u.email,
                }));
            };
            std.mem.sort([]const u8, lines.items, {}, struct {
                fn lt(_: void, a: []const u8, b: []const u8) bool {
                    return std.mem.lessThan(u8, a, b);
                }
            }.lt);
            return state_mod.fingerprint(try std.mem.join(arena, "\n", lines.items));
        }

        fn syncIssueReactions(
            ctx: *Ctx,
            i: usize,
            h: HubIssue,
            number: u64,
            snap: *state_mod.Issue,
            account: ic.User,
            extra: ?std.ArrayList(u64),
        ) Error!void {
            const arena = ctx.arena;
            const forge = ctx.self.targets[i].forge;
            const r = forge.repository();
            // A comment deleted here is deleted or hidden there.
            var live: std.ArrayList(issue_model.Comment) = .empty;
            for (h.comments) |c| if (!c.deleted and !c.purged) try live.append(arena, c);
            const oid_of = try commentOids(arena, r, live.items);
            // Which targets: the issue, comments with reactions here, seen
            // before, or flagged by the pull.
            var targets: std.ArrayList(u64) = .empty;
            try targets.append(arena, 0);
            var oi = oid_of.iterator();
            while (oi.next()) |e| {
                const oid = e.value_ptr.*;
                var want = false;
                for (h.reactions) |hr| if (hr.target) |x| {
                    want = want or x.eql(oid);
                };
                for (snap.reactions) |sr| want = want or sr.comment == e.key_ptr.*;
                if (extra) |x| want = want or std.mem.findScalar(u64, x.items, e.key_ptr.*) != null;
                if (want) try targets.append(arena, e.key_ptr.*);
            }
            var seen: std.ArrayList(state_mod.SeenReaction) = .empty;
            for (targets.items) |cid| {
                const comment: ?u64 = if (cid == 0) null else cid;
                const target_oid: ?Oid = if (cid == 0) null else oid_of.get(cid).?;
                const remote = forge.reactions(arena, number, comment) catch |err| switch (err) {
                    // Deleted there: its reactions with it.
                    error.NotFound => continue,
                    else => |e| return e,
                };
                var others: std.ArrayList(ic.Reaction) = .empty;
                var mine: std.ArrayList([]const u8) = .empty;
                for (remote) |x| {
                    if (std.ascii.eqlIgnoreCase(x.user.login, account.login))
                        try mine.append(arena, x.content)
                    else
                        try others.append(arena, x);
                }
                // In: added and removed there since last seen. A dry run
                // leaves the hub, and the target's Out with it: what the
                // hub would then have it doesn't know.
                const dry = ctx.options.dry_run;
                var taken_in = false;
                for (others.items) |x| {
                    try seen.append(arena, .{
                        .comment = cid,
                        .content = x.content,
                        .login = x.user.login,
                    });
                    const was = for (snap.reactions) |sr| {
                        if (sr.comment == cid and std.mem.eql(u8, sr.content, x.content) and
                            std.mem.eql(u8, sr.login, x.user.login)) break true;
                    } else false;
                    if (was) continue;
                    const emoji = hubEmoji(x.content) orelse continue;
                    taken_in = true;
                    if (dry) continue;
                    const sig = try signature(ctx, i, x.user, ctx.now);
                    _ = ctx.self.repo.react(arena, h.id, .{
                        .target = target_oid,
                        .emoji = emoji,
                        .author = sig,
                    }, .{}) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
                }
                for (snap.reactions) |sr| {
                    if (sr.comment != cid) continue;
                    const still = for (others.items) |x| {
                        if (std.mem.eql(u8, sr.content, x.content) and
                            std.mem.eql(u8, sr.login, x.user.login)) break true;
                    } else false;
                    if (still) continue;
                    const emoji = hubEmoji(sr.content) orelse continue;
                    taken_in = true;
                    if (dry) continue;
                    const sig = try signature(ctx, i, .{ .login = sr.login }, ctx.now);
                    _ = ctx.self.repo.react(arena, h.id, .{
                        .target = target_oid,
                        .emoji = emoji,
                        .present = false,
                        .author = sig,
                    }, .{}) catch |e| if (e == error.OutOfMemory) return error.OutOfMemory;
                }
                // Out: the account shows what people not there reacted with.
                if (dry and taken_in) continue;
                const now = (try ctx.self.repo.find(arena, h.id)) orelse return;
                for (forge_contents) |content| {
                    const emoji = hubEmoji(content).?;
                    var elsewhere = false;
                    for (now.reactions) |hr| {
                        const same_target = sameTarget(hr.target, target_oid);
                        if (!same_target or !sameEmoji(hr.emoji, emoji)) continue;
                        for (hr.users) |u| {
                            const there = for (others.items) |x| {
                                if (!std.mem.eql(u8, x.content, content)) continue;
                                const sig = try signature(ctx, i, x.user, ctx.now);
                                if (std.ascii.eqlIgnoreCase(sig.email, u.email)) break true;
                            } else false;
                            elsewhere = elsewhere or !there;
                        }
                    }
                    const have = for (mine.items) |m| {
                        if (std.mem.eql(u8, m, content)) break true;
                    } else false;
                    if (elsewhere == have) continue;
                    if (dry) {
                        try ctx.planned.append(arena, .{
                            .target = ctx.self.targets[i].name,
                            .number = number,
                            .what = try std.fmt.allocPrint(arena, "{s} {s}{s}", .{
                                if (elsewhere) "react" else "unreact",
                                content,
                                if (comment != null) " on a comment" else "",
                            }),
                        });
                        continue;
                    }
                    try ic.WriteBudget.before(F, &ctx.budgets[i]);
                    const sent = if (elsewhere)
                        forge.react(arena, number, comment, content)
                    else
                        forge.unreact(arena, number, comment, content);
                    // One it won't take (not allowed there, the author
                    // blocked the account): the others go.
                    sent catch |err| {
                        if (!refusal(forge, err)) return err;
                        try ctx.failures.append(arena, .{
                            .target = ctx.self.targets[i].name,
                            .number = number,
                            .err = err,
                            .problem = try arena.dupe(u8, forge.problem()),
                            .refused = true,
                        });
                    };
                }
            }
            snap.reactions = seen.items;
        }

        fn push(
            self: *Self,
            arena: Allocator,
            ctx: *Ctx,
            options: Options,
            pushed: []?exporter.Result,
            /// Per target, the only issues to push; null: all of the run's.
            only: ?[]const std.StringHashMapUnmanaged(void),
        ) Error!usize {
            var created: usize = 0;
            const repositories = try arena.alloc(ic.Repository, self.targets.len);
            for (self.targets, repositories) |t, *r| r.* = t.forge.repository();
            for (self.targets, pushed, 0..) |t, *report, idx| {
                if (ctx.export_stopped[idx]) continue;
                if (only) |o| if (o[idx].count() == 0) continue;
                var e = exporter.Exporter(B, F).init(self.repo, t.forge, t.name);
                const default_mirror = defaultRepository(self);
                const mo = try arena.create(MentionOut);
                mo.* = .{ .ctx = ctx, .target = idx };
                const io = try arena.create(ImageOut);
                io.* = .{ .ctx = ctx, .target = idx };
                const r = e.run(arena, .{
                    .mentions = .{ .context = mo, .call = MentionOut.call },
                    .images = .{ .context = io, .call = ImageOut.call },
                    .labels = ctx.label_map,
                    .default_mirror = default_mirror,
                    .repositories = repositories,
                    .dry_run = options.dry_run,
                    .budget = &ctx.budgets[idx],
                    .deletions = options.deletions and !ctx.hub_deletes_held[idx],
                    .cancel = options.cancel,
                    .only = if (only) |o| &o[idx] else if (ctx.scope) |*sc| sc else null,
                    .hold = &ctx.held_ids[idx],
                    .would_link = if (options.dry_run) &ctx.would_link[idx] else null,
                    .preview = if (options.dry_run) &ctx.states[idx] else null,
                    .logins = blk: {
                        const l = try arena.create(LoginCtx);
                        l.* = .{ .self = self, .ctx = ctx, .target = idx };
                        break :blk .{ .context = l, .call = LoginCtx.loginOf };
                    },
                }) catch |err| blk: {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    break :blk exporter.Result{
                        .target = t.name,
                        .repository = t.forge.repository(),
                        .done = &.{},
                        .failures = &.{},
                        .writes = 0,
                        .stopped = err,
                        .problem = try arena.dupe(u8, t.forge.problem()),
                    };
                };
                ctx.export_stopped[idx] = r.stopped != null;
                created += r.count(.created);
                if (report.*) |*old| {
                    old.done = try std.mem.concat(arena, exporter.Done, &.{ old.done, r.done });
                    // What this pass took up again counts as it went now.
                    var failures: std.ArrayList(exporter.Failure) = .empty;
                    if (only != null or r.stopped != null) for (old.failures) |f| {
                        if (!tookUp(r, f.id)) try failures.append(arena, f);
                    };
                    try failures.appendSlice(arena, r.failures);
                    old.failures = failures.items;
                    old.stopped = r.stopped;
                    old.problem = r.problem;
                    old.not_reached = r.not_reached;
                    old.state_rebuilt = old.state_rebuilt or r.state_rebuilt;
                } else {
                    report.* = r;
                }
            }
            return created;
        }

        fn tookUp(r: exporter.Result, id: []const u8) bool {
            for (r.done) |d| if (std.mem.eql(u8, d.id, id)) return true;
            for (r.failures) |f| if (std.mem.eql(u8, f.id, id)) return true;
            return false;
        }

        /// The closes Forgejo refused for a dependency still open there
        /// (`exporter.Failure.waits`), again: the push has closed it since
        /// (an epic goes before its children, the older first), or the
        /// relations have taken it off. Until a round closes none.
        fn closeWaiting(
            self: *Self,
            arena: Allocator,
            ctx: *Ctx,
            options: Options,
            pushed: []?exporter.Result,
        ) Error!void {
            var before: usize = std.math.maxInt(usize);
            while (true) {
                const only = try arena.alloc(std.StringHashMapUnmanaged(void), pushed.len);
                var count: usize = 0;
                for (only, pushed, self.targets) |*ids, report, t| {
                    ids.* = .empty;
                    const r = report orelse continue;
                    if (!freed(ctx, r, t.name)) continue;
                    for (r.failures) |f| if (f.waits) try ids.put(arena, f.id, {});
                    count += ids.count();
                }
                if (count == 0 or count >= before) return;
                before = count;
                _ = try self.push(arena, ctx, options, pushed, only);
            }
        }

        /// Whether this run closed or deleted an issue on `target`, or took
        /// a dependency off: a close that waited there may go.
        fn freed(ctx: *const Ctx, r: exporter.Result, target: []const u8) bool {
            for (ctx.links.items) |l| {
                if (!l.add and std.mem.eql(u8, l.target, target)) return true;
            }
            for (r.done) |d| {
                if (d.action == .deleted) return true;
                for (d.fields) |f| if (std.mem.eql(u8, f, "state")) return true;
            }
            return false;
        }

        const LoginCtx = struct {
            self: *const Self,
            ctx: *const Ctx,
            target: usize,

            fn loginOf(context: ?*anyopaque, email: []const u8) ?[]const u8 {
                const l: *const LoginCtx = @ptrCast(@alignCast(context.?));
                return loginFor(l.ctx, l.target, email);
            }
        };

        /// Someone's login on target `t`, by the email the hub has: as
        /// `loginOn` finds it, else as a profile there gave it
        /// (`profileLogin`), else as a profile on another forge did, mapped
        /// like another forge's noreply login: by their `[person]` (none
        /// there: none), else the same login.
        fn loginFor(ctx: *const Ctx, t: usize, email: []const u8) ?[]const u8 {
            const self = ctx.self;
            if (self.loginOn(t, email)) |l| return l;
            if (profileLogin(ctx, t, email)) |l| return l;
            for (self.targets, 0..) |o, n| {
                if (n == t) continue;
                const l = profileLogin(ctx, n, email) orelse continue;
                if (self.config) |cfg| if (cfg.personOn(o.name, l)) |p| {
                    return p.loginOn(self.targets[t].name);
                };
                return l;
            }
            return null;
        }

        /// The login on target `t` whose profile gave the hub `email`: as
        /// the mirror state notes it, this run's import read it, or an
        /// import before the mirror did (`Target.logins`).
        fn profileLogin(ctx: *const Ctx, t: usize, email: []const u8) ?[]const u8 {
            if (ctx.states[t].loginOf(email)) |l| return l;
            var it = ctx.imports[t].users.valueIterator();
            while (it.next()) |u| if (std.ascii.eqlIgnoreCase(u.email, email)) return u.login;
            const l = ctx.self.targets[t].logins orelse return null;
            return l.call(l.context, email);
        }

        /// The people this run's import of target `i` read from profiles,
        /// and assignees `Target.logins` knows, into its state: later runs
        /// assign them by login there.
        fn notePeople(ctx: *Ctx, i: usize) Allocator.Error!void {
            const r = ctx.self.targets[i].forge.repository();
            var it = ctx.imports[i].users.valueIterator();
            while (it.next()) |u| try notePerson(ctx, i, r, u.login, u.email);
            const l = ctx.self.targets[i].logins orelse return;
            for (ctx.hub) |h| for (h.assignees) |a| {
                if (ctx.states[i].loginOf(a.email) != null) continue;
                const login = l.call(l.context, a.email) orelse continue;
                try notePerson(ctx, i, r, login, a.email);
            };
        }

        fn notePerson(
            ctx: *Ctx,
            i: usize,
            r: ic.Repository,
            login: []const u8,
            email: []const u8,
        ) Allocator.Error!void {
            if (exporter.noreplyLogin(r, email) != null) return;
            if (ctx.states[i].loginOf(email)) |known| {
                if (std.mem.eql(u8, known, login)) return;
            }
            try ctx.states[i].putPerson(ctx.arena, .{ .login = login, .email = email });
        }

        /// Someone's login on target `t`, for assigning them there, from
        /// the email the hub has:
        ///
        /// 1. Their `[person]`'s login there, by the email.
        /// 2. The login a noreply address of that forge names.
        /// 3. The login another forge's noreply address names, as
        ///    `[person]` maps it (none there: none), else the same login:
        ///    people mostly keep theirs, and forges assign only people with
        ///    access to the repository (another one is refused, not retried).
        ///
        /// Pulls go the same way, so an assignee stays one person.
        pub fn loginOn(self: *const Self, t: usize, email: []const u8) ?[]const u8 {
            const name = self.targets[t].name;
            if (self.config) |cfg| if (cfg.personByEmail(email)) |p| {
                if (p.loginOn(name)) |l| return l;
            };
            if (exporter.noreplyLogin(self.targets[t].forge.repository(), email)) |l| return l;
            for (self.targets, 0..) |o, n| {
                if (n == t) continue;
                const l = exporter.noreplyLogin(o.forge.repository(), email) orelse continue;
                if (self.config) |cfg| if (cfg.personOn(o.name, l)) |p| return p.loginOn(name);
                return l;
            }
            return null;
        }

        /// No state under the mirror's name: an export's, if there was one.
        fn adoptExport(
            self: *Self,
            arena: Allocator,
            t: Target,
        ) Error!state_mod.State {
            const r = t.forge.repository();
            const name = try state_mod.exportName(arena, r);
            if (std.mem.eql(u8, name, t.name)) return .{};
            var old = try Store.init(self.repo.backend, name);
            const s = (try old.load(arena, null)) orelse return .{};
            return if (s.matches(r)) s else .{};
        }

        // --- Pull.

        fn numberOn(ctx: *const Ctx, i: usize, issue: HubIssue) ?u64 {
            const r = ctx.self.targets[i].forge.repository();
            for (issue.provider_ids) |pid| if (r.numberOf(pid)) |n| {
                if (!ctx.states[i].isGone(n)) return n;
            };
            return null;
        }

        fn hubByUuid(ctx: *const Ctx, uuid: []const u8) ?*HubIssue {
            for (ctx.hub) |*h| if (std.mem.eql(u8, h.id, uuid)) return h;
            return null;
        }

        /// The forge `target` stopped the run: in `failures` too, with
        /// its words.
        /// A change there whose author the forge doesn't say.
        fn ghostChange(ctx: *Ctx, uuid: []const u8, i: usize, time: i64, what: Change.What) !void {
            try ctx.changes.append(ctx.arena, .{
                .uuid = uuid,
                .target = i,
                .time = time,
                .actor = .{ .login = "ghost" },
                .what = what,
            });
        }

        fn stopBy(ctx: *Ctx, result: *Result, i: usize, err: anyerror) Allocator.Error!void {
            try failure(ctx, i, null, err);
            result.stopped = err;
            result.problem = ctx.failures.getLast().problem;
        }

        fn listTarget(ctx: *Ctx, i: usize) Error!void {
            const arena = ctx.arena;
            const forge = ctx.self.targets[i].forge;
            try forge.check(arena);
            // A token that can't say which account it is (Forgejo's limited
            // to the repository): the one the state knows; the push learns
            // it from its first write.
            ctx.me[i] = forge.me(arena) catch |err| switch (err) {
                error.Forbidden => ctx.states[i].account orelse .{ .login = "" },
                else => return err,
            };
            ctx.original[i] = try forge.originalUrl(arena);
            if (ctx.scope) |sc| {
                for (ctx.hub) |h| if (sc.contains(h.id)) if (numberOn(ctx, i, h)) |n| {
                    try readOne(ctx, i, n);
                };
                for (ctx.unlinked[i].items) |n| try readOne(ctx, i, n);
                return;
            }
            var cursor: ?[]const u8 = null;
            while (true) {
                if (ctx.options.cancel) |c| if (c.load(.acquire)) return error.Canceled;
                const page = try forge.issues(arena, .{
                    .state = .all,
                    .cursor = cursor,
                    .since = ctx.since[i],
                });
                for (page.issues) |ri| {
                    if (!ri.pull_request) try ctx.remotes[i].put(arena, ri.number, ri);
                }
                cursor = page.next orelse break;
            }
        }

        /// Whether `author` is the mirror there: now, or an account it
        /// wrote as before (`State.trusted`). Only then does a marker say
        /// the text is a copy of ours.
        fn ours(ctx: *const Ctx, i: usize, author: ic.User) bool {
            return ctx.me[i].sameAccount(author) or ctx.states[i].trusts(author);
        }

        /// Comments hidden there: deleted here (the push deletes them on
        /// the other forges and leaves them there); unhidden: restored here.
        fn pullHidden(ctx: *Ctx, i: usize) Error!void {
            const arena = ctx.arena;
            const t = ctx.self.targets[i];
            const r = t.forge.repository();
            const st = &ctx.states[i];
            var now: std.AutoHashMapUnmanaged(u64, void) = .empty;
            for (try t.forge.hidden(arena)) |x| try now.put(arena, x.comment, {});
            for (ctx.hub) |h| {
                if (h.deleted or numberOn(ctx, i, h) == null) continue;
                // The hub's comments by their ID there.
                for (h.comments) |rec| {
                    const cid = rec.provider_comment_id orelse continue;
                    const id = exporter.commentNumber(r, cid) orelse continue;
                    const target = if (rec.exported_commit) |x|
                        Oid.parseHex(rec.oid.object_format, x) catch continue
                    else
                        rec.oid;
                    const c = for (h.comments) |x| {
                        if (x.oid.eql(target)) break x;
                    } else continue;
                    const is = now.contains(id);
                    const was = st.isHidden(id);
                    if (is) {
                        if (!was) try st.hidden.append(arena, id);
                        if (c.deleted) continue;
                        ctx.pulled[i].hidden += 1;
                        try ghostChange(ctx, h.id, i, ctx.now, .{ .comment_delete = target });
                    } else if (was) {
                        const k = std.mem.findScalar(u64, st.hidden.items, id).?;
                        _ = st.hidden.swapRemove(k);
                        if (!c.deleted) continue;
                        ctx.pulled[i].unhidden += 1;
                        try ghostChange(ctx, h.id, i, ctx.now, .{ .comment_restore = target });
                    }
                }
            }
        }

        /// Whether a UUID someone sent is new here: no issue has it, and
        /// none had it and was purged.
        fn newHere(ctx: *const Ctx, uuid: []const u8) Error!bool {
            if (!uuid_fmt.isCanonical(uuid) or hubByUuid(ctx, uuid) != null) return false;
            const tomb = try std.fmt.allocPrint(ctx.arena, "{s}{s}", .{ purge.ref_prefix, uuid });
            return (try ctx.self.repo.backend.resolveRef(tomb)) == null;
        }

        /// Since when target `i` is listed: what changed since its last
        /// listing, or null for every issue (the first run, `full`, or
        /// `full_every` gone by).
        fn sinceOf(ctx: *const Ctx, i: usize) ?i64 {
            // `only` lists nothing; its issues are read one by one.
            if (ctx.scope != null) return null;
            const r = ctx.self.targets[i].forge.repository();
            return listingSince(&ctx.states[i], ctx.options, ctx.now, r);
        }

        /// One issue there, as a listing would show it; none when it's
        /// gone (the pull then looks at why).
        fn readOne(ctx: *Ctx, i: usize, number: u64) Error!void {
            if (ctx.remotes[i].contains(number)) return;
            const ri = ctx.self.targets[i].forge.issue(ctx.arena, number) catch |err| switch (err) {
                error.NotFound => return,
                else => |e| return e,
            };
            if (!ri.pull_request) try ctx.remotes[i].put(ctx.arena, number, ri);
        }

        /// `Options.only` without the forge copies whose event showed
        /// nothing the mirror hasn't seen there, counted in `current`.
        fn unseen(ctx: *const Ctx, result: *Result) Error![]const Only {
            var left: std.ArrayList(Only) = .empty;
            for (ctx.options.only) |o| {
                if (seenAlready(ctx, o)) {
                    result.current += 1;
                } else try left.append(ctx.arena, o);
            }
            return left.items;
        }

        fn seenAlready(ctx: *const Ctx, o: Only) bool {
            const f = switch (o) {
                .forge => |f| f,
                .issue => return false,
            };
            const seen = f.seen orelse return false;
            const i = for (ctx.self.targets, 0..) |t, i| {
                if (std.mem.eql(u8, t.name, f.target)) break i;
            } else return false;
            const s = for (ctx.states[i].issues.items) |*s| {
                if (s.number == f.number) break s;
            } else return false;
            // The forge's word, as `pullLinked` takes it: an issue whose
            // `updated_at` and comment count didn't move didn't change. A
            // snapshot keeps the time it was read (or made) at; the
            // mirror's own writes after it leave it older, never newer.
            if (seen.updated > s.updated or seen.comments != s.remote_comments) return false;
            const c = seen.comment orelse return true;
            for (s.comments) |had| {
                if (had.id == c.id) return exporter.sameContent(had.body, c.body);
            }
            return false;
        }

        /// `Options.only` as the issues here, and per target the numbers
        /// linked to none.
        fn scopeOf(ctx: *Ctx) Error!void {
            const arena = ctx.arena;
            var sc: std.StringHashMapUnmanaged(void) = .empty;
            ctx.unlinked = try arena.alloc(std.ArrayList(u64), ctx.self.targets.len);
            for (ctx.unlinked) |*u| u.* = .empty;
            for (ctx.options.only) |o| switch (o) {
                .issue => |id| if (hubByUuid(ctx, id) != null) try sc.put(arena, id, {}),
                .forge => |f| for (ctx.self.targets, 0..) |t, i| {
                    if (!std.mem.eql(u8, t.name, f.target)) continue;
                    if (uuidOn(ctx, i, f.number)) |uuid| {
                        try sc.put(arena, uuid, {});
                    } else try ctx.unlinked[i].append(arena, f.number);
                },
            };
            ctx.scope = sc;
        }

        /// A number opened on a migrated copy can be the same issue on its
        /// source: read that one too, as one of the run's, so the pull
        /// links them instead of importing it again.
        fn readSources(ctx: *Ctx) Error!void {
            for (ctx.self.targets, 0..) |_, i| {
                const j = migratedFromTarget(ctx, i) orelse continue;
                for (ctx.unlinked[i].items) |n| {
                    const uuid = uuidOn(ctx, j, n) orelse continue;
                    try ctx.scope.?.put(ctx.arena, uuid, {});
                    try readOne(ctx, j, n);
                }
            }
        }

        /// The target this one's repository was migrated from, if it is
        /// in the run: then their numbers are the same.
        fn migratedFromTarget(ctx: *const Ctx, i: usize) ?usize {
            const url = ctx.original[i] orelse return null;
            for (ctx.self.targets, 0..) |t, j| {
                if (j == i) continue;
                const r = t.forge.repository();
                var buf: [512]u8 = undefined;
                const want = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{
                    r.host, r.owner, r.name,
                }) catch continue;
                var u = url;
                if (std.mem.find(u8, u, "://")) |p| u = u[p + 3 ..];
                u = std.mem.trimEnd(u8, u, "/");
                if (std.mem.endsWith(u8, u, ".git")) u = u[0 .. u.len - 4];
                if (std.ascii.eqlIgnoreCase(u, want)) return j;
            }
            return null;
        }

        /// The issue here that is `number` on target `j`: linked, or
        /// imported from there this run.
        fn uuidOn(ctx: *const Ctx, j: usize, number: u64) ?[]const u8 {
            if (ctx.imported[j].get(number)) |u| return u;
            for (ctx.hub) |h| if (numberOn(ctx, j, h) == number) return h.id;
            return null;
        }

        fn linkedOn(ctx: *const Ctx, i: usize, uuid: []const u8) bool {
            const h = hubByUuid(ctx, uuid) orelse return false;
            return numberOn(ctx, i, h.*) != null;
        }

        /// An issue here that looks like `ri` (same title, created within a
        /// minute) on a forge pulled before, not on this one yet.
        fn lookalike(ctx: *const Ctx, i: usize, ri: ic.Issue) ?[]const u8 {
            const title = std.mem.trim(u8, ri.title, " \t");
            for (ctx.self.targets, 0..) |_, j| {
                if (j == i or !ctx.done[j]) continue;
                var it = ctx.remotes[j].valueIterator();
                while (it.next()) |rj| {
                    if (!std.mem.eql(u8, std.mem.trim(u8, rj.title, " \t"), title)) continue;
                    if (@abs(rj.created.seconds - ri.created.seconds) > 60) continue;
                    const uuid = uuidOn(ctx, j, rj.number) orelse continue;
                    if (linkedOn(ctx, i, uuid)) continue;
                    if (ctx.states[i].isApart(ri.number, uuid)) continue;
                    return uuid;
                }
            }
            return null;
        }

        fn linkHere(ctx: *Ctx, i: usize, uuid: []const u8, number: u64) Error!void {
            const r = ctx.self.targets[i].forge.repository();
            if (!ctx.options.dry_run)
                try exporter.recordIssueLink(ctx.self.repo, ctx.arena, uuid, r, number);
            ctx.pulled[i].linked += 1;
            try ctx.touched[i].put(ctx.arena, uuid, {});
        }

        /// The hub's comments by their ID on `r`: an export record's
        /// comment, or one that came from there.
        fn commentOids(
            arena: Allocator,
            r: ic.Repository,
            comments: []const issue_model.Comment,
        ) Allocator.Error!std.AutoHashMapUnmanaged(u64, Oid) {
            var out: std.AutoHashMapUnmanaged(u64, Oid) = .empty;
            for (comments) |c| {
                const cid = c.provider_comment_id orelse continue;
                const id = exporter.commentNumber(r, cid) orelse continue;
                const oid = if (c.exported_commit) |target|
                    Oid.parseHex(c.oid.object_format, target) catch continue
                else
                    c.oid;
                try out.put(arena, id, oid);
            }
            return out;
        }

        fn linkComment(
            ctx: *Ctx,
            uuid: []const u8,
            r: ic.Repository,
            number: u64,
            oid: Oid,
            id: u64,
        ) Error!void {
            if (ctx.options.dry_run) return;
            try exporter.recordCommentLink(ctx.self.repo, ctx.arena, uuid, r, number, oid, id);
        }

        fn pullTarget(ctx: *Ctx, i: usize) Error!void {
            const arena = ctx.arena;
            const t = ctx.self.targets[i];
            const forge = t.forge;
            const r = forge.repository();
            const remote = &ctx.remotes[i];
            // The hub's issues linked here, by number: with `only`, the
            // run's, the ones read.
            var linked: std.AutoHashMapUnmanaged(u64, *HubIssue) = .empty;
            for (ctx.hub) |*h| if (numberOn(ctx, i, h.*)) |n| {
                if (ctx.inScope(h.id)) try linked.put(arena, n, h);
            };

            var pre = remote.iterator();
            while (pre.next()) |e| {
                const ri = e.value_ptr.*;
                const copy = text.strip(ri.body).marker != null and ours(ctx, i, ri.author);
                if (linked.contains(ri.number) or copy) continue;
                try ctx.incoming[i].put(arena, ri.number, {});
            }
            // What `pullLinked` reads of each, at once.
            var reads: std.ArrayList(ic.Read) = .empty;
            var ahead = remote.iterator();
            while (ahead.next()) |e| {
                const ri = e.value_ptr.*;
                const h = linked.get(ri.number) orelse continue;
                if (h.deleted) continue;
                const snap = ctx.states[i].find(h.id);
                if (ctx.since[i] != null) if (snap) |x| {
                    const at = if (ri.updated) |u| u.seconds else 0;
                    if (x.updated == at and x.remote_comments == (ri.comments orelse 0)) continue;
                };
                if (ri.comments != 0) try reads.append(arena, .{ .comments = ri.number });
                // The timeline only says who changed what: where the
                // issue moved (`Attribution` reads it for the others).
                if (snap) |x| if (x.updated != if (ri.updated) |u| u.seconds else 0) {
                    try reads.append(arena, .{ .timeline = ri.number });
                };
            }
            prefetch(ctx, i, reads.items);
            var it = remote.iterator();
            while (it.next()) |e| {
                var ri = e.value_ptr.*;
                if (linked.get(ri.number)) |h| {
                    // Deleted here: its copy there is closed or gone, and
                    // nothing of it comes back (no snapshot either, else the
                    // push would close it again on every run).
                    if (!h.deleted) try pullLinked(ctx, i, h, ri);
                    continue;
                }
                // Marked by someone else: theirs, opened there. Sent from
                // their clone when it names a UUID new here: it keeps it.
                var sent_uuid: ?[]const u8 = null;
                if (text.strip(ri.body).marker) |mk| if (!ours(ctx, i, ri.author)) {
                    if (mk == .issue and try newHere(ctx, mk.issue)) {
                        sent_uuid = mk.issue;
                        ctx.pulled[i].sent += 1;
                    } else ctx.pulled[i].foreign_markers += 1;
                    ri.body = text.withoutMarker(ri.body);
                };
                // A copy this repository made, its record lost: link it.
                // Only one our account wrote: a marker of anyone else's is
                // a claim, gone above.
                if (ours(ctx, i, ri.author)) if (text.strip(ri.body).marker) |mk| {
                    if (mk == .issue) if (hubByUuid(ctx, mk.issue)) |h| {
                        if (numberOn(ctx, i, h.*) == null) {
                            // A dry run counts it, and its push sees it there.
                            if (ctx.options.dry_run)
                                try ctx.would_link[i].put(arena, h.id, ri.number);
                            try linkHere(ctx, i, h.id, ri.number);
                        }
                        continue;
                    };
                    // Another hub's copy, or a purged issue's: not ours to take.
                    ctx.pulled[i].unknown_markers += 1;
                    continue;
                };
                switch (ctx.options.import_state) {
                    .all => {},
                    .open => if (ri.state != .open) continue,
                    .closed => if (ri.state != .closed) continue,
                }
                // A migrated copy: the same number on its source.
                const source = if (sent_uuid == null) migratedFromTarget(ctx, i) else null;
                if (source) |j| if (uuidOn(ctx, j, ri.number)) |uuid| {
                    // And the same title: one made by hand on the copy can
                    // take a number the source uses too.
                    const src = ctx.remotes[j].get(ri.number);
                    const same_title = if (src) |x| sameText(x.title, ri.title) else false;
                    if (same_title and !linkedOn(ctx, i, uuid)) {
                        try linkHere(ctx, i, uuid, ri.number);
                        continue;
                    }
                };
                // Looks like an issue here: proposed, or linked if confirmed.
                const st = &ctx.states[i];
                const saved = for (st.proposals.items) |p| {
                    if (p.number != ri.number) continue;
                    if (hubByUuid(ctx, p.uuid) == null or linkedOn(ctx, i, p.uuid)) continue;
                    break p.uuid;
                } else null;
                const proposal = if (sent_uuid == null)
                    saved orelse lookalike(ctx, i, ri)
                else
                    null;
                if (proposal) |uuid| {
                    for (st.proposals.items, 0..) |p, k| if (p.number == ri.number) {
                        _ = st.proposals.orderedRemove(k);
                        break;
                    };
                    if (ctx.options.link) {
                        try linkHere(ctx, i, uuid, ri.number);
                        continue;
                    }
                    if (ctx.options.reject) {
                        try st.apart.append(arena, .{ .number = ri.number, .uuid = uuid });
                    } else {
                        try st.proposals.append(arena, .{ .number = ri.number, .uuid = uuid });
                        ctx.pulled[i].proposed += 1;
                        continue;
                    }
                }
                // Opened there: imported.
                if (ctx.options.dry_run) {
                    ctx.pulled[i].imported += 1;
                    continue;
                }
                const done = try ctx.imports[i].importAs(arena, r, ri, null, sent_uuid);
                try ctx.imported[i].put(arena, ri.number, done.id);
                ctx.pulled[i].imported += 1;
            }

            // Linked issues no longer listed: deleted, or transferred. A
            // listing of changes doesn't show the rest: the next full one.
            if (ctx.since[i] != null) return;
            var li = linked.iterator();
            while (li.next()) |e| {
                const number = e.key_ptr.*;
                if (remote.contains(number)) continue;
                const h = e.value_ptr.*;
                if (h.deleted) continue;
                const got = forge.issue(arena, number) catch |err| switch (err) {
                    error.NotFound => {
                        try ghostChange(ctx, h.id, i, ctx.now, .issue_delete);
                        continue;
                    },
                    else => |x| return x,
                };
                const here = try std.fmt.allocPrint(arena, "{s}/{s}", .{ r.owner, r.name });
                if (got.repo_path) |p| if (!std.ascii.eqlIgnoreCase(p, here)) {
                    // Transferred: no longer this forge's copy.
                    // A dry run's too: its push previews a new copy there.
                    try ctx.states[i].gone.append(arena, number);
                    ctx.states[i].remove(h.id);
                    ctx.pulled[i].transferred += 1;
                };
            }
        }

        /// Reads a phase is about to make on forge `i`, at once where it
        /// can: a full listing's thousand wait for the network once per
        /// few. Worth it from a handful; what fails here is read again.
        fn prefetch(ctx: *Ctx, i: usize, reads: []const ic.Read) void {
            if (comptime !@hasDecl(F, "prefetch")) return;
            if (reads.len < 8) return;
            ctx.self.targets[i].forge.prefetch(ctx.arena, reads) catch {};
        }

        fn forgetPrefetched(ctx: *Ctx) void {
            if (comptime !@hasDecl(F, "prefetch")) return;
            for (ctx.self.targets) |t| t.forge.forgetPrefetched();
        }

        fn pullLinked(ctx: *Ctx, i: usize, h: *HubIssue, ri: ic.Issue) Error!void {
            const arena = ctx.arena;
            const snap = ctx.states[i].find(h.id);
            const seen_at = if (ri.updated) |u| u.seconds else 0;
            const count = ri.comments orelse 0;
            if (ctx.since[i] != null) if (snap) |s| {
                if (s.updated == seen_at and s.remote_comments == count) return;
            };
            var seen: state_mod.Issue = if (snap) |s| s.* else .{
                .uuid = h.id,
                .number = ri.number,
                .title = undefined,
                .body = undefined,
            };
            try exporter.observe(arena, &seen, ri);
            const before = ctx.changes.items.len;
            try ctx.examined[i].put(arena, h.id, {});
            try pullComments(ctx, i, h, ri, snap, &seen);
            try ctx.observed[i].put(arena, h.id, seen);
            if (snap == null) {
                try pullUnseen(ctx, i, h, ri);
                if (ctx.changes.items.len > before) try ctx.touched[i].put(arena, h.id, {});
                return;
            }
            const base = snap.?;
            const since = base.updated;
            const body = text.strip(ri.body).text;
            var add: Attribution = .{ .ctx = ctx, .target = i, .uuid = h.id, .number = ri.number };
            add.since = since;
            const at = ri.updated;
            if (!std.mem.eql(u8, &base.title, &seen.title))
                try add.change(.title, ri.author, at, .{ .title = ri.title });
            // Edited there, the copy cut for GitHub's limit would cut it
            // here too: the hub's whole text stays, and goes back.
            if (!exporter.sameContent(base.body, ri.body) and !base.cut) {
                const hub_body = try refIn(ctx, i, body);
                const editor = try editorOf(ctx, i, ri.number, null);
                try add.change(.body, editor orelse ri.author, at, .{ .body = hub_body });
                const last = &ctx.changes.items[ctx.changes.items.len - 1];
                last.editor_unknown = editor == null and
                    std.mem.eql(u8, last.actor.login, ri.author.login);
            }
            const reason_moved = ri.state == .closed and ri.state_reason != null and
                base.reason != ri.state_reason;
            const wrong_close = ri.state == .closed and base.state == .open and
                try closedByOthersCommit(ctx, i, h, add.events(), since);
            if (wrong_close) {
                // Not taken in: the push reopens it, as it is open here.
                ctx.pulled[i].wrong_closes += 1;
                try ctx.touched[i].put(arena, h.id, {});
            } else if (base.state != ri.state or reason_moved) {
                const closing = ri.state == .closed;
                const who = if (closing) ri.closed_by orelse ri.author else ri.author;
                const when = if (closing) ri.closed orelse at else at;
                try add.change(.state, who, when, .{ .state = .{
                    .state = ri.state,
                    .reason = ri.state_reason,
                } });
            }
            const ms = ri.milestone orelse "";
            if (!std.mem.eql(u8, base.milestone orelse "", ms))
                try add.change(.milestone, ri.author, at, .{ .milestone = ms });
            // Locked or unlocked there; who did it the forge doesn't say.
            if (ri.locked) |on| if (on != base.locked) {
                const time = if (at) |x| x.seconds else ctx.now;
                const lock: Change.What = .{ .lock = .{ .on = on, .reason = ri.lock_reason } };
                try ghostChange(ctx, h.id, i, time, lock);
            };
            const was = try labels_mod.split(arena, base.labels, ctx.label_map);
            const now = try labels_mod.split(arena, ri.labels, ctx.label_map);
            if (was.priority != now.priority)
                try add.change(.labels, ri.author, at, .{ .priority = now.priority });
            const wf_moved = !sameOpt(was.workflow, now.workflow);
            if (wf_moved) try add.change(.labels, ri.author, at, .{ .workflow = now.workflow });
            const gh = ctx.self.targets[i].forge.repository().forge == .github;
            const ladd, const lremove = try labelDelta(arena, gh, was.plain, now.plain);
            if (ladd.len > 0 or lremove.len > 0) try add.change(.labels, ri.author, at, .{
                .labels = .{ .add = ladd, .remove = lremove },
            });
            // Logins ignore case, as GitHub's labels do.
            const aadd, const aremove =
                try labelDelta(arena, true, base.assignees, seen.assignees);
            if (aadd.len > 0 or aremove.len > 0) {
                var users: std.ArrayList(ic.User) = .empty;
                for (ri.assignees) |u| for (aadd) |x| if (std.mem.eql(u8, u.login, x)) {
                    try users.append(arena, u);
                };
                try add.change(.assignees, ri.author, at, .{
                    .assignees = .{ .add = users.items, .remove = aremove },
                });
            }
            if (ctx.changes.items.len > before) try ctx.touched[i].put(arena, h.id, {});
        }

        /// A linked issue the mirror hasn't seen there: sent as you, or
        /// imported, since its last run, or the state lost. Without a
        /// snapshot, a difference alone doesn't say which side changed. So
        /// a field comes in only where the forge says it was changed there
        /// (its timeline, `closed_at`, the text's editor), and then the
        /// later change wins, as ever (`applyOne`). The rest is the hub's,
        /// and the push writes it. Of labels and assignees only the adds:
        /// one missing there may never have been there.
        fn pullUnseen(ctx: *Ctx, i: usize, h: *const HubIssue, ri: ic.Issue) Error!void {
            const arena = ctx.arena;
            const forge = ctx.self.targets[i].forge.repository().forge;
            const at = ri.updated;
            var add: Attribution = .{
                .ctx = ctx,
                .target = i,
                .uuid = h.id,
                .number = ri.number,
                .unseen = true,
            };
            if (!sameText(ri.title, h.title) and add.last(.title) != null)
                try add.change(.title, ri.author, at, .{ .title = ri.title });

            if (!exporter.maybeCut(forge, h.description, ri.body, .body) and
                !try wasHere(ctx, i, ri.body, h.description, h.description_history))
            {
                const edited = try editedThere(ctx, i, ri.number, null, ri.body);
                if (edited) |e| try ctx.changes.append(arena, .{
                    .uuid = h.id,
                    .target = i,
                    .time = if (at) |t| t.seconds else ctx.now,
                    .actor = e.by orelse ri.author,
                    .editor_unknown = e.by == null,
                    .what = .{ .body = try refIn(ctx, i, text.strip(ri.body).text) },
                    .unseen = true,
                });
            }

            const closed = ri.state == .closed;
            if (closed != ctx.self.repo.isDone(h.*)) {
                const known = add.last(.state) != null or (closed and ri.closed != null);
                if (closed and try closedByOthersCommit(ctx, i, h, add.events(), 0)) {
                    ctx.pulled[i].wrong_closes += 1;
                    try ctx.touched[i].put(arena, h.id, {});
                } else if (known) {
                    const who = if (closed) ri.closed_by orelse ri.author else ri.author;
                    const when = if (closed) ri.closed orelse at else at;
                    try add.change(.state, who, when, .{ .state = .{
                        .state = ri.state,
                        .reason = ri.state_reason,
                    } });
                }
            }

            const ms = ri.milestone orelse "";
            if (!std.mem.eql(u8, ctx.milestoneOf(i, h.*) orelse "", ms) and
                add.last(.milestone) != null)
                try add.change(.milestone, ri.author, at, .{ .milestone = ms });

            // The forge doesn't say when it was locked: taken in where the
            // lock was never set here.
            if (ri.locked orelse false) if (!h.locked and lastSet(h.*, "X-Locked") == null) {
                const time = if (at) |t| t.seconds else ctx.now;
                const lock: Change.What = .{ .lock = .{ .on = true, .reason = ri.lock_reason } };
                try ghostChange(ctx, h.id, i, time, lock);
                ctx.changes.items[ctx.changes.items.len - 1].unseen = true;
            };

            const now = try labels_mod.split(arena, ri.labels, ctx.label_map);
            const more, _ = try labelDelta(arena, forge == .github, h.labels, now.plain);
            const prio = now.priority != null and now.priority != h.priority;
            const flow = now.workflow != null and !sameOpt(now.workflow, h.workflow);
            if (more.len > 0 or prio or flow) if (add.last(.labels)) |t| {
                if (more.len > 0 and t > (lastSet(h.*, "Labels") orelse h.created))
                    try add.change(.labels, ri.author, at, .{
                        .labels = .{ .add = more, .remove = &.{} },
                    });
                if (prio) try add.change(.labels, ri.author, at, .{ .priority = now.priority });
                if (flow) try add.change(.labels, ri.author, at, .{ .workflow = now.workflow });
            };

            var users: std.ArrayList(ic.User) = .empty;
            for (ri.assignees) |u| {
                for (h.assignees) |a| {
                    const l = loginFor(ctx, i, a.email) orelse continue;
                    if (std.ascii.eqlIgnoreCase(l, u.login)) break;
                } else try users.append(arena, u);
            }
            if (users.items.len > 0) if (add.last(.assignees)) |t| {
                if (t > (lastSet(h.*, "Assignee") orelse h.created))
                    try add.change(.assignees, ri.author, at, .{
                        .assignees = .{ .add = users.items, .remove = &.{} },
                    });
            };
        }

        /// Whether text `there` is one this repository has, or had: the
        /// forge's copy is that version then, not someone's edit there.
        /// As written there, and with its references as they come in.
        fn wasHere(
            ctx: *const Ctx,
            i: usize,
            there: []const u8,
            current: []const u8,
            history: []const issue_model.Revision,
        ) Allocator.Error!bool {
            const own = text.strip(there).text;
            for ([_][]const u8{ own, try refIn(ctx, i, own) }) |t| {
                if (sameText(t, current)) return true;
                for (history) |rev| if (sameText(t, rev.text)) return true;
            }
            return false;
        }

        /// By whom; null: the forge doesn't say.
        const Edited = struct { by: ?ic.User };

        /// Whether `there`, the body (`comment` null) or a comment, may
        /// have been edited there; null: no. A copy the mirror wrote (its
        /// header) has mentions and images its own way, which don't all come
        /// back the same: an edit only where the forge names someone else.
        fn editedThere(
            ctx: *Ctx,
            i: usize,
            number: u64,
            comment: ?u64,
            there: []const u8,
        ) Error!?Edited {
            const copy = text.headerOf(there).len > 0;
            if (try editorOf(ctx, i, number, comment)) |u|
                return if (copy and ours(ctx, i, u)) null else .{ .by = u };
            const says = ctx.editors.get(editorsKey(i, number)).? != null;
            return if (says or copy) null else .{ .by = null };
        }

        fn editorsKey(i: usize, number: u64) u64 {
            return (@as(u64, @intCast(i)) << 48) | number;
        }

        /// Decision 2 on 39debbe: a close by a commit whose "fixes #n"
        /// names another issue here, in the numbers commits use (the
        /// `commitNumbers` mirror's, else the default's): numbers differ
        /// between forges, so a commit pushed to all of them closes the
        /// wrong one on some.
        fn closedByOthersCommit(
            ctx: *Ctx,
            i: usize,
            h: *const HubIssue,
            events: []const ic.Event,
            since: i64,
        ) Error!bool {
            var k = events.len;
            const sha = while (k > 0) {
                k -= 1;
                const e = events[k];
                if (e.kind == .state and e.time.seconds > since) break e.commit orelse return false;
            } else return false;
            const forge = ctx.self.targets[i].forge;
            const message = (try forge.commitMessage(ctx.arena, sha)) orelse return false;
            var buf: [8]u64 = undefined;
            const named = closingRefs(message, &buf);
            if (named.len == 0) return false;
            const numbers = if (ctx.self.config) |cfg| blk: {
                const m = cfg.commitNumbersMirror() orelse return false;
                break :blk m.repository() catch return false;
            } else defaultRepository(ctx.self) orelse return false;
            for (named) |n| for (h.provider_ids) |pid| {
                if (numbers.numberOf(pid) == n) return false;
            };
            return true;
        }

        /// "Ada (edited on GitHub)": the author's name, for an edit whose
        /// editor isn't known.
        fn editedNote(ctx: *const Ctx, target: usize, name: []const u8) ![]const u8 {
            const forge = ctx.self.targets[target].forge.repository().siteName();
            return std.fmt.allocPrint(ctx.arena, "{s} (edited on {s})", .{ name, forge });
        }

        /// Who edited the body (`comment` null) or a comment, where the
        /// forge says (GitHub's GraphQL), once per issue and run.
        fn editorOf(ctx: *Ctx, i: usize, number: u64, comment: ?u64) Error!?ic.User {
            const g = try ctx.editors.getOrPut(ctx.arena, editorsKey(i, number));
            if (!g.found_existing) {
                const forge = ctx.self.targets[i].forge;
                g.value_ptr.* = forge.editors(ctx.arena, number) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // The author, with the note, as where it doesn't say.
                    else => null,
                };
            }
            const list = g.value_ptr.* orelse return null;
            for (list) |e| if (e.comment == comment) return e.user;
            return null;
        }

        fn pullComments(
            ctx: *Ctx,
            i: usize,
            h: *HubIssue,
            ri: ic.Issue,
            snap: ?*const state_mod.Issue,
            observed: *state_mod.Issue,
        ) Error!void {
            const arena = ctx.arena;
            const forge = ctx.self.targets[i].forge;
            const r = forge.repository();
            // None there, the listing says: none to read (one deleted
            // there counts down).
            const none: []const ic.Comment = &.{};
            const remote = if (ri.comments == 0) none else try forge.comments(arena, ri.number);
            const by_id = try commentOids(arena, r, h.comments);
            var by_oid: std.StringHashMapUnmanaged(*const issue_model.Comment) = .empty;
            for (h.comments) |*c| {
                const hex = c.oid.hex();
                try by_oid.put(arena, try arena.dupe(u8, hex.slice()), c);
            }
            var linked_oids: std.AutoHashMapUnmanaged([Oid.max_byte_len]u8, void) = .empty;
            var bi = by_id.valueIterator();
            while (bi.next()) |o| try linked_oids.put(arena, o.bytes, {});
            var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
            var comments: std.ArrayList(state_mod.Comment) = .empty;
            for (remote) |rc| {
                try seen.put(arena, rc.id, {});
                if (rc.reactions == null or rc.reactions.? > 0) {
                    const gop = try ctx.react_comments[i].getOrPut(arena, h.id);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    try gop.value_ptr.append(arena, rc.id);
                }
                var stripped = text.strip(rc.body);
                var body = rc.body;
                // Marked by someone else: a comment of theirs, sent from
                // their clone when the marker names a commit.
                var sent: ?[]const u8 = null;
                if (stripped.marker != null and by_id.get(rc.id) == null and
                    !ours(ctx, i, rc.author))
                {
                    // A commit here already is a claim, not something sent.
                    sent = importer.sentCommit(rc.body);
                    if (sent) |x| if (by_oid.get(x) != null) {
                        sent = null;
                    };
                    if (sent != null) {
                        ctx.pulled[i].sent += 1;
                    } else ctx.pulled[i].foreign_markers += 1;
                    body = text.withoutMarker(rc.body);
                    stripped = text.strip(body);
                }
                if (by_id.get(rc.id)) |oid| {
                    try comments.append(arena, try observedComment(arena, oid, rc));
                    const hex = oid.hex();
                    const s = snap orelse {
                        const hc = by_oid.get(hex.slice()) orelse continue;
                        try unseenComment(ctx, i, h, ri.number, hc, rc);
                        continue;
                    };
                    const known = s.comment(hex.slice()) orelse continue;
                    if (exporter.sameContent(known.body, stripped.text)) continue;
                    if (s.cutComment(hex.slice())) continue;
                    const editor = try editorOf(ctx, i, ri.number, rc.id);
                    try ctx.changes.append(arena, .{
                        .uuid = h.id,
                        .target = i,
                        .time = if (rc.updated) |u| u.seconds else ctx.now,
                        .actor = editor orelse rc.author,
                        .editor_unknown = editor == null,
                        .what = .{ .comment_edit = .{
                            .oid = oid,
                            .text = try refIn(ctx, i, stripped.text),
                            .at = if (rc.updated) |u| u.seconds else ctx.now,
                        } },
                    });
                    continue;
                }
                // Posted by a push that stopped before its record: by our
                // account only, as for issues.
                if (ours(ctx, i, rc.author)) if (stripped.marker) |mk| {
                    const known = if (mk == .comment) by_oid.get(mk.comment) else null;
                    if (known == null) ctx.pulled[i].unknown_markers += 1;
                    if (known) |c| {
                        try linkComment(ctx, h.id, r, ri.number, c.oid, rc.id);
                        try comments.append(arena, try observedComment(arena, c.oid, rc));
                        try ctx.touched[i].put(arena, h.id, {});
                    }
                    continue;
                };
                if (std.mem.trim(u8, body, " \t\r\n").len == 0) continue;
                // The same text as a comment here not on this forge yet (a
                // migrated copy's): linked, not imported again.
                const hub_text = try refIn(ctx, i, body);
                const same = for (h.comments) |*hc| {
                    if (hc.kind != .comment or hc.deleted) continue;
                    if (linked_oids.contains(hc.oid.bytes)) continue;
                    const ht = try hc.currentText(arena);
                    if (sameText(ht, hub_text)) break hc;
                } else null;
                if (same) |hc| {
                    try linked_oids.put(arena, hc.oid.bytes, {});
                    try linkComment(ctx, h.id, r, ri.number, hc.oid, rc.id);
                    try comments.append(arena, try observedComment(arena, hc.oid, rc));
                    try ctx.touched[i].put(arena, h.id, {});
                    continue;
                }
                var copy = rc;
                copy.body = hub_text;
                try ctx.changes.append(arena, .{
                    .uuid = h.id,
                    .target = i,
                    .time = rc.created.seconds,
                    .actor = rc.author,
                    .what = .{ .comment_new = copy },
                    .sent = sent,
                    // As `Exporter.content`: `\r\n` as git keeps it.
                    .observed_body = state_mod.textPrint(stripped.text),
                });
            }
            observed.comments = comments.items;
            // Linked comments gone there: deleted.
            const s = snap orelse return;
            for (s.comments) |kc| {
                if (seen.contains(kc.id)) continue;
                const c = by_oid.get(kc.oid) orelse continue;
                if (c.deleted) continue;
                try ghostChange(ctx, h.id, i, ctx.now, .{ .comment_delete = c.oid });
            }
        }

        /// `pullUnseen` for a linked comment: an edit there of a text it
        /// never had here.
        fn unseenComment(
            ctx: *Ctx,
            i: usize,
            h: *const HubIssue,
            number: u64,
            hc: *const issue_model.Comment,
            rc: ic.Comment,
        ) Error!void {
            const updated = rc.updated orelse return;
            if (updated.seconds <= rc.created.seconds or hc.deleted or hc.purged) return;
            const here = try hc.currentText(ctx.arena);
            const forge = ctx.self.targets[i].forge.repository().forge;
            if (exporter.maybeCut(forge, here, rc.body, .comment)) return;
            if (try wasHere(ctx, i, rc.body, here, hc.history)) return;
            const edited = (try editedThere(ctx, i, number, rc.id, rc.body)) orelse
                return;
            try ctx.changes.append(ctx.arena, .{
                .uuid = h.id,
                .target = i,
                .time = updated.seconds,
                .actor = edited.by orelse rc.author,
                .editor_unknown = edited.by == null,
                .what = .{ .comment_edit = .{
                    .oid = hc.oid,
                    .text = try refIn(ctx, i, text.strip(rc.body).text),
                    .at = updated.seconds,
                } },
                .unseen = true,
            });
        }

        fn observedComment(arena: Allocator, oid: Oid, rc: ic.Comment) !state_mod.Comment {
            const hex = oid.hex();
            return .{
                .oid = try arena.dupe(u8, hex.slice()),
                .id = rc.id,
                .body = exporter.content(rc.body),
                .header = fingerprint(text.headerOf(rc.body)),
            };
        }

        /// The mass guard for deletes made here: per target, the issues and
        /// comments deleted here that are still there. More than
        /// `max_deletes`, without `confirm`: none of them go out this run.
        fn holdHubDeletes(ctx: *Ctx) Error![]const Held {
            const arena = ctx.arena;
            const n = ctx.self.targets.len;
            ctx.hub_deletes_held = try arena.alloc(bool, n);
            @memset(ctx.hub_deletes_held, false);
            var held: std.ArrayList(Held) = .empty;
            if (!ctx.options.deletions or ctx.options.confirm) return held.items;
            for (ctx.self.targets, 0..) |t, i| {
                var these: std.ArrayList(Held) = .empty;
                for (ctx.hub) |h| {
                    if (!ctx.inScope(h.id)) continue;
                    const snap = ctx.states[i].find(h.id) orelse continue;
                    const number = numberOn(ctx, i, h) orelse snap.number;
                    if (h.deleted) {
                        try these.append(arena, .{
                            .target = t.name,
                            .number = number,
                            .what = "deleted here",
                        });
                        continue;
                    }
                    for (h.comments) |c| {
                        if (c.kind != .comment or !(c.deleted or c.purged)) continue;
                        const hex = c.oid.hex();
                        for (snap.comments) |k| if (std.mem.eql(u8, k.oid, hex.slice())) {
                            try these.append(arena, .{
                                .target = t.name,
                                .number = number,
                                .what = "comment deleted here",
                            });
                            break;
                        };
                    }
                }
                if (these.items.len <= ctx.options.max_deletes) continue;
                ctx.hub_deletes_held[i] = true;
                ctx.unsettled[i] = true;
                try held.appendSlice(arena, these.items);
            }
            return held.items;
        }

        // --- Apply.

        /// Applies the pulled changes; returns the deletes it held.
        fn apply(ctx: *Ctx) Error![]const Held {
            const arena = ctx.arena;
            std.mem.sort(Change, ctx.changes.items, {}, Change.order);
            // The mass guard.
            var deletes: u32 = 0;
            for (ctx.changes.items) |c| {
                if (c.isDelete()) deletes += 1;
                if (c.what == .labels) deletes += @intCast(c.what.labels.remove.len);
            }
            const hold = deletes > ctx.options.max_deletes and !ctx.options.confirm;
            var held: std.ArrayList(Held) = .empty;
            for (ctx.changes.items) |c| {
                const removes = c.what == .labels and c.what.labels.remove.len > 0;
                if (hold and (c.isDelete() or removes)) {
                    const issue = hubByUuid(ctx, c.uuid).?;
                    try held.append(arena, .{
                        .target = ctx.self.targets[c.target].name,
                        .number = numberOn(ctx, c.target, issue.*) orelse 0,
                        .what = @tagName(c.what),
                    });
                    // Not dropped: the push mustn't overwrite the held change.
                    try ctx.held_ids[c.target].put(arena, c.uuid, {});
                    _ = ctx.touched[c.target].remove(c.uuid);
                    ctx.unsettled[c.target] = true;
                    if (c.what != .labels) continue;
                }
                if (ctx.options.dry_run) {
                    ctx.pulled[c.target].applied += 1;
                    continue;
                }
                applyOne(ctx, c, hold) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    // Its snapshot stays: the next run sees the change again.
                    try ctx.held_ids[c.target].put(arena, c.uuid, {});
                    _ = ctx.touched[c.target].remove(c.uuid);
                    ctx.unsettled[c.target] = true;
                    try failure(ctx, c.target, null, err);
                };
            }
            return held.items;
        }

        /// The author time of the last change here of `key`
        /// ("description": the text) since the issue was opened; null: none.
        fn lastSet(issue: HubIssue, key: []const u8) ?i64 {
            var t: ?i64 = null;
            if (std.mem.eql(u8, key, "description")) {
                for (issue.description_history) |rev| t = rev.author.time;
            } else for (issue.comments) |c| for (c.changes) |ch| {
                if (std.ascii.eqlIgnoreCase(ch.key, key)) t = c.author.time;
            };
            return t;
        }

        /// When this repository last set what change `c` sets (`t`, its
        /// author time): kept between the last run and now, but for an
        /// issue that run hadn't seen there.
        fn seenHere(ctx: *const Ctx, c: Change, t: i64) i64 {
            if (c.unseen) return @min(t, ctx.now);
            const last = ctx.states[c.target].last_run;
            return std.math.clamp(t, @min(last, ctx.now), ctx.now);
        }

        fn signature(ctx: *Ctx, target: usize, u: ic.User, t: i64) Error!Signature {
            const r = ctx.self.targets[target].forge.repository();
            if (std.mem.eql(u8, u.login, "ghost")) return .{
                .name = try std.fmt.allocPrint(ctx.arena, "someone on {s}", .{r.siteName()}),
                .email = try importer.noreplyEmail(ctx.arena, r, "ghost"),
                .time = t,
                .tz_offset_minutes = 0,
            };
            return ctx.imports[target].identity(ctx.arena, r, u, .{ .seconds = t });
        }

        fn applyOne(ctx: *Ctx, c: Change, hold: bool) Error!void {
            const arena = ctx.arena;
            const repo = ctx.self.repo;
            const issue = (try repo.find(arena, c.uuid)) orelse return;
            const author = try signature(ctx, c.target, c.actor, c.time);
            const pulled = &ctx.pulled[c.target];
            const later = struct {
                fn f(x: *Ctx, iss: HubIssue, key: []const u8, ch: Change) bool {
                    return ch.time > seenHere(x, ch, lastSet(iss, key) orelse iss.created);
                }
            }.f;
            switch (c.what) {
                .title => |v| {
                    if (std.mem.eql(u8, v, issue.title)) return;
                    if (!later(ctx, issue, "Title", c)) return keep(pulled);
                    _ = try repo.edit(arena, c.uuid, .{ .title = v, .author = author }, .{});
                },
                .body => |v| {
                    if (sameText(v, issue.description)) return;
                    if (!later(ctx, issue, "description", c)) return keep(pulled);
                    const note = if (c.editor_unknown)
                        try editedNote(ctx, c.target, author.name)
                    else
                        null;
                    _ = try repo.edit(arena, c.uuid, .{
                        .description = v,
                        .author = author,
                        .original = .{ .author = note },
                    }, .{});
                },
                .state => |v| {
                    const closed = repo.isDone(issue);
                    if (closed == (v.state == .closed)) return;
                    if (!later(ctx, issue, "State", c)) return keep(pulled);
                    _ = repo.setState(arena, c.uuid, .{
                        .state = if (v.state == .closed) .closed else .open,
                        .reason = if (v.state != .closed) null else if (v.reason) |x|
                            x.reason()
                        else
                            null,
                        .author = author,
                    }, .{}) catch |err| switch (err) {
                        // The hub's rules (a parent closes after its
                        // children): it stays here, and the push says so.
                        error.OpenDescendants, error.ClosedAncestor => return keep(pulled),
                        else => |x| return x,
                    };
                },
                .lock => |v| {
                    if (v.on == issue.locked) return;
                    if (!later(ctx, issue, "X-Locked", c)) return keep(pulled);
                    _ = try repo.edit(arena, c.uuid, .{
                        .locked = v.on,
                        .lock_reason = if (v.on) v.reason else null,
                        .author = author,
                    }, .{});
                },
                .priority => |v| {
                    if (v == issue.priority) return;
                    if (!later(ctx, issue, "Priority", c)) return keep(pulled);
                    _ = try repo.edit(arena, c.uuid, .{
                        .priority = if (v) |p| .{ .set = p } else .clear,
                        .author = author,
                    }, .{});
                },
                .workflow => |v| {
                    if (sameOpt(v, issue.workflow)) return;
                    if (!later(ctx, issue, "X-Workflow-State", c)) return keep(pulled);
                    _ = try repo.edit(arena, c.uuid, .{
                        .workflow = if (v) |x| .{ .set = x } else .clear,
                        .author = author,
                    }, .{});
                },
                .milestone => |v| {
                    if (std.mem.eql(u8, v, ctx.milestoneOf(c.target, issue) orelse "")) return;
                    if (!later(ctx, issue, "Milestone", c)) return keep(pulled);
                    _ = try repo.edit(arena, c.uuid, .{
                        .milestone = try milestoneHere(ctx, c.target, issue, v),
                        .author = author,
                    }, .{});
                },
                .labels => |v| {
                    // GitHub's `bug` is the hub's `Bug`.
                    const r = ctx.self.targets[c.target].forge.repository();
                    const gh = r.forge == .github;
                    var add: std.ArrayList([]const u8) = .empty;
                    // One the hub can't take (a comma) is left there, as
                    // an import leaves it.
                    for (v.add) |l| if (labelIn(issue.labels, l, gh) == null) {
                        if (labels_fmt.validate(l)) |_| try add.append(arena, l) else |_| {}
                    };
                    var remove: std.ArrayList([]const u8) = .empty;
                    // Each spelling here (`Bug` and `bug`): GitHub had one for them.
                    if (!hold) for (v.remove) |l| for (issue.labels) |here| {
                        const same = if (gh)
                            std.ascii.eqlIgnoreCase(l, here)
                        else
                            std.mem.eql(u8, l, here);
                        if (same and !contains(remove.items, here)) try remove.append(arena, here);
                    };
                    if (add.items.len == 0 and remove.items.len == 0) return;
                    _ = repo.edit(arena, c.uuid, .{
                        .add_labels = add.items,
                        .remove_labels = remove.items,
                        .author = author,
                    }, .{}) catch |err| switch (err) {
                        // No room here for the new ones: left there, and the
                        // push leaves them too. What went there goes here.
                        error.TooManyLabels, error.InvalidLabel => {
                            if (ctx.observed[c.target].getPtr(c.uuid)) |seen| {
                                seen.left_labels = try std.mem.concat(arena, []const u8, &.{
                                    seen.left_labels, add.items,
                                });
                            }
                            if (remove.items.len == 0) return;
                            _ = try repo.edit(arena, c.uuid, .{
                                .remove_labels = remove.items,
                                .author = author,
                            }, .{});
                        },
                        else => |x| return x,
                    };
                },
                .assignees => |v| {
                    var add: std.ArrayList(fields_fmt.Assignee) = .empty;
                    for (v.add) |u| {
                        const sig = try signature(ctx, c.target, u, c.time);
                        var have = false;
                        for (issue.assignees) |a| {
                            have = have or std.ascii.eqlIgnoreCase(a.email, sig.email);
                            const l = loginFor(ctx, c.target, a.email) orelse continue;
                            have = have or std.ascii.eqlIgnoreCase(l, u.login);
                        }
                        if (!have) try add.append(arena, .byEmail(sig.email));
                    }
                    var remove: std.ArrayList([]const u8) = .empty;
                    for (v.remove) |login| for (issue.assignees) |a| {
                        const l = loginFor(ctx, c.target, a.email) orelse continue;
                        if (std.ascii.eqlIgnoreCase(l, login)) try remove.append(arena, a.email);
                    };
                    if (add.items.len == 0 and remove.items.len == 0) return;
                    _ = try repo.edit(arena, c.uuid, .{
                        .add_assignees = add.items,
                        .remove_assignees = remove.items,
                        .author = author,
                    }, .{});
                },
                .comment_new => |rc| {
                    const r = ctx.self.targets[c.target].forge.repository();
                    const receipt = repo.comment(arena, c.uuid, .{
                        .text = rc.body,
                        .original = .{
                            .provider_comment_id = try r.commentId(arena, rc.id),
                            .sent_commit = c.sent,
                        },
                        .author = author,
                    }, .{}) catch |err| switch (err) {
                        error.TooLong, error.InvalidText, error.EmptyText => return,
                        else => |x| return x,
                    };
                    if (ctx.observed[c.target].getPtr(c.uuid)) |snap| {
                        const hex = receipt.tip.hex();
                        var comments: std.ArrayList(state_mod.Comment) =
                            .fromOwnedSlice(@constCast(snap.comments));
                        try comments.append(arena, .{
                            .oid = try arena.dupe(u8, hex.slice()),
                            .id = rc.id,
                            .body = c.observed_body.?,
                        });
                        snap.comments = comments.items;
                    }
                },
                .comment_edit => |e| {
                    const hc = for (issue.comments) |hc| {
                        if (hc.oid.eql(e.oid)) break hc;
                    } else return;
                    const now_text = try hc.currentText(arena);
                    if (sameText(now_text, e.text)) return;
                    var last_edit = hc.author.time;
                    for (hc.history) |rev| last_edit = rev.author.time;
                    if (e.at <= seenHere(ctx, c, last_edit)) return keep(pulled);
                    // Text the hub can't take, as for a new comment: as it is here.
                    _ = repo.commentEvent(arena, c.uuid, .{
                        .target = e.oid,
                        .event = .edit,
                        .text = e.text,
                        .author = author,
                        .message = if (c.editor_unknown) try std.fmt.allocPrint(
                            arena,
                            "Edit comment on {s}, by its author or someone else",
                            .{ctx.self.targets[c.target].forge.repository().siteName()},
                        ) else null,
                    }, .{}) catch |err| switch (err) {
                        error.TooLong, error.InvalidText, error.EmptyText => return,
                        else => |x| return x,
                    };
                },
                .comment_delete => |oid| {
                    if (!ctx.options.deletions) return;
                    _ = repo.commentEvent(arena, c.uuid, .{
                        .target = oid,
                        .event = .delete,
                        .author = author,
                    }, .{}) catch |err| switch (err) {
                        error.CommentNotFound => return,
                        else => |x| return x,
                    };
                },
                .comment_restore => |oid| {
                    _ = repo.commentEvent(arena, c.uuid, .{
                        .target = oid,
                        .event = .restore,
                        .author = author,
                    }, .{}) catch |err| switch (err) {
                        error.CommentNotFound => return,
                        else => |x| return x,
                    };
                },
                .issue_delete => {
                    if (!ctx.options.deletions or issue.deleted) return;
                    _ = try repo.setDeleted(arena, c.uuid, .{ .author = author }, .{});
                },
            }
            pulled.applied += 1;
        }

        fn keep(pulled: *Pulled) void {
            pulled.kept_here += 1;
        }
    };
}

/// The numbers `close(s|d)`, `fix(es|ed)` and `resolve(s|d)` name in a
/// commit message (`Fixes #12, closes #3`), into `buf`.
fn closingRefs(message: []const u8, buf: []u64) []const u64 {
    var n: usize = 0;
    const words = [_][]const u8{
        "close", "closes", "closed", "fix", "fixes", "fixed", "resolve", "resolves", "resolved",
    };
    var it = std.mem.tokenizeAny(u8, message, " \t\r\n,;:()");
    var keyword = false;
    while (it.next()) |w| {
        if (keyword and w.len > 1 and w[0] == '#') {
            if (std.fmt.parseInt(u64, w[1..], 10)) |num| {
                if (n < buf.len) {
                    buf[n] = num;
                    n += 1;
                }
            } else |_| {}
            keyword = false;
            continue;
        }
        keyword = false;
        for (words) |k| if (std.ascii.eqlIgnoreCase(w, k)) {
            keyword = true;
        };
    }
    return buf[0..n];
}

/// The reactions both forges know, by their API names.
const forge_contents = [_][]const u8{
    "+1", "-1", "laugh", "confused", "heart", "hooray", "rocket", "eyes",
};
const emoji_chars = [_][]const u8{ "👍", "👎", "😄", "😕", "❤️", "🎉", "🚀", "👀" };

/// A forge's reaction as the hub writes it: `:+1:`.
fn hubEmoji(content: []const u8) ?[]const u8 {
    inline for (forge_contents) |c| if (std.mem.eql(u8, c, content)) return ":" ++ c ++ ":";
    return null;
}

/// `:+1:`, `+1` and 👍 are one reaction.
fn sameEmoji(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, canonical(a), canonical(b));
}

/// A reaction as the forges name it (`+1`, `heart`), whichever way it is
/// written here; null for one they don't have.
pub fn forgeEmoji(e: []const u8) ?[]const u8 {
    const c = canonical(e);
    for (forge_contents) |x| if (std.mem.eql(u8, x, c)) return x;
    return null;
}

fn canonical(e: []const u8) []const u8 {
    const bare = std.mem.trim(u8, e, ":");
    for (emoji_chars, forge_contents) |ch, c| {
        const plain = std.mem.trimEnd(u8, ch, "\u{fe0f}");
        if (std.mem.eql(u8, e, ch) or std.mem.eql(u8, e, plain)) return c;
    }
    return bare;
}

pub fn sameTarget(a: ?Oid, b: ?Oid) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return x.eql(y);
}

fn sameOpt(a: ?[]const u8, b: ?[]const u8) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x, y);
}

/// The same text as git keeps it: CRLF as LF, outer blanks aside.
fn sameText(a: []const u8, b: []const u8) bool {
    const x = std.mem.trim(u8, a, " \t\r\n");
    const y = std.mem.trim(u8, b, " \t\r\n");
    return std.mem.eql(u8, &state_mod.textPrint(x), &state_mod.textPrint(y));
}

const contains = importer.contains;

/// What `now` has that `base` hasn't, and the other way round.
/// GitHub's label names ignore case: `bug` there is `Bug` here.
fn labelDelta(
    arena: Allocator,
    ignore_case: bool,
    base: []const []const u8,
    now: []const []const u8,
) Allocator.Error!struct { []const []const u8, []const []const u8 } {
    if (!ignore_case) return delta(arena, base, now);
    var add: std.ArrayList([]const u8) = .empty;
    var remove: std.ArrayList([]const u8) = .empty;
    for (now) |x| if (labelIn(base, x, true) == null) try add.append(arena, x);
    for (base) |x| if (labelIn(now, x, true) == null) try remove.append(arena, x);
    return .{ add.items, remove.items };
}

/// `x` in `set` (ignoring case when asked), as `set` spells it.
fn labelIn(set: []const []const u8, x: []const u8, ignore_case: bool) ?[]const u8 {
    for (set) |y| {
        const same = if (ignore_case) std.ascii.eqlIgnoreCase(x, y) else std.mem.eql(u8, x, y);
        if (same) return y;
    }
    return null;
}

fn delta(
    arena: Allocator,
    base: []const []const u8,
    now: []const []const u8,
) Allocator.Error!struct { []const []const u8, []const []const u8 } {
    var add: std.ArrayList([]const u8) = .empty;
    var remove: std.ArrayList([]const u8) = .empty;
    for (now) |x| if (!contains(base, x)) try add.append(arena, x);
    for (base) |x| if (!contains(now, x)) try remove.append(arena, x);
    return .{ add.items, remove.items };
}

// --- Tests: a hub on the simulator and two FakeForges.

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const FakeForge = @import("../import/FakeForge.zig");
const TestRepo = @import("../engine/test_repo.zig").TestRepo;

const World = struct {
    fx: TestRepo = .{},
    arena: Allocator = undefined,
    repo: repo_mod.Repo(GitSim) = undefined,
    gh: FakeForge = undefined,
    cb: FakeForge = undefined,
    targets: [2]Mirror(GitSim, FakeForge).Target = undefined,
    config: ?repo_config.RepoConfig = null,
    remote: ?[]const u8 = null,

    fn setUp(w: *World, seed: u64) !void {
        w.arena, _, w.repo = try w.fx.open(seed);
        w.gh = .init(w.arena);
        w.gh.repo = .{ .forge = .github, .host = "github.com", .owner = "acme", .name = "app" };
        w.cb = .init(w.arena);
        w.cb.can_delete = true;
        // Forgejo has no sub-issues: a parent depends on its child.
        w.cb.sub_issues = false;
        // Forges' clocks run ahead of the hub's start, as real time does.
        w.gh.clock = 1_800_000_000;
        w.cb.clock = 1_800_000_000;
        w.targets = .{
            .{ .name = "github", .forge = &w.gh, .is_default = true },
            .{ .name = "codeberg", .forge = &w.cb },
        };
    }

    fn run(w: *World, options: Options) !Result {
        var m = Mirror(GitSim, FakeForge).init(w.repo, &w.targets);
        if (w.config) |*c| m.config = c;
        m.remote = w.remote;
        return m.run(w.arena, options);
    }

    /// A run with nothing to do: no writes anywhere. It may still note
    /// what the last run's writes did there (the forge's times); the run
    /// after it leaves the state refs where they were.
    fn quiet(w: *World) !void {
        const gw = w.gh.writes;
        const cw = w.cb.writes;
        const r = try w.run(.{});
        try testing.expectEqual(gw, w.gh.writes);
        try testing.expectEqual(cw, w.cb.writes);
        for (r.pulled) |p| try testing.expectEqual(@as(u32, 0), p.applied + p.imported);
        const before = try w.repo.backend.listRefs(w.arena, state_mod.ref_prefix);
        _ = try w.run(.{});
        try testing.expectEqual(gw, w.gh.writes);
        try testing.expectEqual(cw, w.cb.writes);
        const after = try w.repo.backend.listRefs(w.arena, state_mod.ref_prefix);
        try testing.expectEqual(before.len, after.len);
        for (before, after) |x, y| {
            try testing.expectEqualStrings(x.name, y.name);
            try testing.expect(x.oid.eql(y.oid));
        }
    }

    /// A dry run: it must move no ref here (issues, milestones,
    /// attachments, the mirror states) nor write there.
    fn dryRun(w: *World, options: Options) !Result {
        const before = try w.repo.backend.listRefs(w.arena, "refs/");
        const gw = w.gh.writes;
        const cw = w.cb.writes;
        var o = options;
        o.dry_run = true;
        const r = try w.run(o);
        const after = try w.repo.backend.listRefs(w.arena, "refs/");
        try testing.expectEqual(before.len, after.len);
        for (before, after) |x, y| {
            try testing.expectEqualStrings(x.name, y.name);
            try testing.expect(x.oid.eql(y.oid));
        }
        try testing.expectEqual(gw, w.gh.writes);
        try testing.expectEqual(cw, w.cb.writes);
        return r;
    }

    /// The mirror states gone, as when a state ref is lost.
    fn dropStates(w: *World) !void {
        for (w.targets) |t| {
            const ref = try std.fmt.allocPrint(w.arena, "refs/issuez-mirror/{s}", .{t.name});
            const tip = (try w.repo.backend.resolveRef(ref)) orelse continue;
            try w.repo.backend.updateRefs(&.{.{ .name = ref, .op = .{ .delete = tip } }});
        }
    }

    /// A hub issue's number on forge `f`: its `Provider-ID` there.
    fn numberOn(f: *const FakeForge, h: HubIssue) ?u64 {
        for (h.provider_ids) |pid| if (f.repo.numberOf(pid)) |n| return n;
        return null;
    }

    fn copy(w: *World, f: *FakeForge, id: []const u8) !*FakeForge.Issue {
        const issue = (try w.repo.find(w.arena, id)).?;
        for (issue.provider_ids) |pid| if (f.repo.numberOf(pid)) |n| return f.get(n).?;
        return error.NotThere;
    }
};

test "mirror: an issue opened on one forge reaches the other, and edits go round" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(51);
    // Opened on GitHub by ada, with a comment by bob.
    const n = try w.gh.openBy("ada", "Crash on start", "It crashes.");
    _ = try w.gh.commentBy(n, "bob", "Same here");
    const r = try w.run(.{});
    try testing.expectEqual(@as(u32, 1), r.pulled[0].imported);
    try testing.expectEqual(@as(usize, 1), w.cb.count());
    const hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqual(@as(?u64, n), World.numberOn(&w.gh, hub));
    const on_cb = try w.copy(&w.cb, hub.id);
    try testing.expectEqualStrings("It crashes.", text.strip(on_cb.body).text);
    try testing.expectEqual(@as(usize, 1), on_cb.comments.items.len);
    try w.quiet();

    // Codeberg renames it and comments; GitHub labels it.
    const c = try w.cb.by(on_cb.number, "ada", .title);
    c.title = "Crash at start";
    _ = try w.cb.commentBy(on_cb.number, "carol", "On Codeberg too");
    const g = try w.gh.by(n, "bob", .labels);
    g.labels = &.{"bug"};
    _ = try w.run(.{});
    const after = (try w.repo.find(w.arena, hub.id)).?;
    try testing.expectEqualStrings("Crash at start", after.title);
    try testing.expectEqualStrings("bug", after.labels[0]);
    try testing.expectEqualStrings("Crash at start", g.title);
    try testing.expectEqualStrings("bug", c.labels[0]);
    try testing.expectEqual(@as(usize, 2), g.comments.items.len);
    try testing.expectEqual(@as(usize, 2), c.comments.items.len);
    try testing.expectEqual(@as(usize, 0), after.conflicts.len);
    try w.quiet();

    // Both rename: the later wins everywhere.
    const g2 = try w.gh.by(n, "bob", .title);
    g2.title = "Earlier name";
    const c2 = try w.cb.by(on_cb.number, "ada", .title);
    c2.title = "Later name";
    // Codeberg's change is later than GitHub's.
    c2.events.items[c2.events.items.len - 1].time.seconds += 100;
    _ = try w.run(.{});
    try testing.expectEqualStrings("Later name", (try w.repo.find(w.arena, hub.id)).?.title);
    try testing.expectEqualStrings("Later name", g2.title);
    try testing.expectEqualStrings("Later name", c2.title);
    try w.quiet();
}

test "mirror: only some issues: read by number, the rest left for a full run" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(64);
    const a = try w.repo.create(w.arena, .{ .title = "A" }, .{});
    const b = try w.repo.create(w.arena, .{ .title = "B" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    const a_gh = try w.copy(&w.gh, a.id);
    const b_cb = try w.copy(&w.cb, b.id);

    // A renamed on GitHub, B renamed here: the event is A's.
    const g = try w.gh.by(a_gh.number, "bob", .title);
    g.title = "A, renamed";
    _ = try w.repo.edit(w.arena, b.id, .{ .title = "B, renamed" }, .{});
    const listed = w.gh.listed + w.cb.listed;
    const only = [_]Only{.{ .forge = .{ .target = "github", .number = a_gh.number } }};
    const r = try w.run(.{ .only = &only });
    try testing.expectEqual(listed, w.gh.listed + w.cb.listed);
    try testing.expectEqual(@as(usize, 0), r.held.len);
    try testing.expectEqualStrings("A, renamed", (try w.repo.find(w.arena, a.id)).?.title);
    try testing.expectEqualStrings("A, renamed", (try w.copy(&w.cb, a.id)).title);
    // B wasn't the run's: not pushed, and not taken for deleted.
    try testing.expectEqualStrings("B", b_cb.title);
    try testing.expect(!(try w.repo.find(w.arena, b.id)).?.deleted);
    // The next full run takes it.
    _ = try w.run(.{});
    try testing.expectEqualStrings("B, renamed", b_cb.title);
    try w.quiet();

    // Opened on Codeberg: its number, imported, and on GitHub too.
    const n = try w.cb.openBy("ada", "C", "New.");
    const only_c = [_]Only{.{ .forge = .{ .target = "codeberg", .number = n } }};
    const rc = try w.run(.{ .only = &only_c });
    try testing.expectEqual(@as(u32, 1), rc.pulled[1].imported);
    try testing.expectEqual(@as(usize, 3), w.gh.count());

    // By its ID here, a change on Codeberg.
    const c = try w.cb.by((try w.copy(&w.cb, a.id)).number, "ada", .labels);
    c.labels = &.{"bug"};
    const only_a = [_]Only{.{ .issue = a.id }};
    _ = try w.run(.{ .only = &only_a });
    try testing.expectEqualStrings("bug", (try w.repo.find(w.arena, a.id)).?.labels[0]);
    try testing.expectEqualStrings("bug", (try w.copy(&w.gh, a.id)).labels[0]);
    try w.quiet();

    // Deleted on Codeberg, the run's issue: the delete comes in.
    (try w.copy(&w.cb, b.id)).deleted = true;
    const only_b = [_]Only{.{ .issue = b.id }};
    _ = try w.run(.{ .only = &only_b });
    try testing.expect((try w.repo.find(w.arena, b.id)).?.deleted);
    try testing.expect(!(try w.repo.find(w.arena, a.id)).?.deleted);
}

fn seenOn(number: u64, seen: Seen) Only {
    return .{ .forge = .{ .target = "github", .number = number, .seen = seen } };
}

test "mirror: an event the mirror has seen: no request to any forge" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(66);
    const a = try w.repo.create(w.arena, .{ .title = "A" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    const a_gh = try w.copy(&w.gh, a.id);
    const id = try w.gh.commentBy(a_gh.number, "bob", "First.");
    _ = try w.run(.{});
    try w.quiet();
    var store = try state_mod.Store(GitSim).init(w.repo.backend, "github");
    const st = (try store.load(w.arena, null)).?;
    const snap = st.find(a.id).?;
    const seen: Seen = .{ .updated = snap.updated, .comments = snap.remote_comments };

    // What the state has, or older: the run reads nothing.
    const calls = w.gh.calls + w.cb.calls;
    var older = seen;
    older.updated -= 5;
    for ([_]Seen{ seen, older }) |x| {
        const r = try w.run(.{ .only = &.{seenOn(a_gh.number, x)} });
        try testing.expectEqual(@as(u32, 1), r.current);
        try testing.expectEqual(calls, w.gh.calls + w.cb.calls);
    }
    // Its comment as the state has it: the same.
    var said = seen;
    said.comment = .{ .id = id, .body = "First." };
    const r_said = try w.run(.{ .only = &.{seenOn(a_gh.number, said)} });
    try testing.expectEqual(@as(u32, 1), r_said.current);
    try testing.expectEqual(calls, w.gh.calls + w.cb.calls);

    // The comment edited there, the issue's time unmoved: it comes in.
    for (a_gh.comments.items) |*c| if (c.id == id) {
        c.body = "First, edited.";
    };
    said.comment.?.body = "First, edited.";
    const r_edit = try w.run(.{ .only = &.{seenOn(a_gh.number, said)} });
    try testing.expectEqual(@as(u32, 0), r_edit.current);
    const hub = (try w.repo.find(w.arena, a.id)).?;
    const came = for (hub.comments) |c| {
        if (std.mem.eql(u8, c.subject, "First, edited.")) break true;
    } else false;
    try testing.expect(came);

    // Renamed there since: later than the state, read and taken in.
    const g = try w.gh.by(a_gh.number, "bob", .title);
    g.title = "A, renamed";
    var later = seen;
    later.updated = g.updated;
    const r = try w.run(.{ .only = &.{seenOn(a_gh.number, later)} });
    try testing.expectEqual(@as(u32, 0), r.current);
    try testing.expectEqualStrings("A, renamed", (try w.repo.find(w.arena, a.id)).?.title);
    try testing.expectEqualStrings("A, renamed", (try w.copy(&w.cb, a.id)).title);
}

test "mirror: a listing of what changed; every issue once a day" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(65);
    const clock = &w.repo.backend.world.clock;
    var ids: [6][]const u8 = undefined;
    for (&ids, 0..) |*id, k| {
        const title = try std.fmt.allocPrint(w.arena, "Issue {d}", .{k});
        id.* = (try w.repo.create(w.arena, .{ .title = title }, .{})).id;
    }
    _ = try w.repo.react(w.arena, ids[3], .{ .emoji = ":+1:" }, .{});
    // The forges' clocks where the hub's is, moving on together.
    const later = struct {
        fn by(wd: *World, c: anytype, seconds: i64) void {
            c.now += seconds;
            wd.gh.clock = c.now;
            wd.cb.clock = c.now;
        }
    }.by;
    later(&w, clock, 0);
    _ = try w.run(.{});
    try w.quiet();
    // Two hours on, a change on GitHub: a run that lists it saves when.
    later(&w, clock, 7200);
    const a = try w.gh.by((try w.copy(&w.gh, ids[0])).number, "bob", .title);
    a.title = "Issue 0, renamed";
    _ = try w.run(.{});

    // An hour on, one change: one page of the listing, not all three.
    later(&w, clock, 3600);
    const b = try w.gh.by((try w.copy(&w.gh, ids[1])).number, "bob", .title);
    b.title = "Issue 1, renamed";
    const pages = w.gh.listed;
    _ = try w.run(.{});
    try testing.expectEqual(pages + 1, w.gh.listed);
    try testing.expectEqualStrings("Issue 1, renamed", (try w.repo.find(w.arena, ids[1])).?.title);
    try testing.expectEqualStrings("Issue 1, renamed", (try w.copy(&w.cb, ids[1])).title);

    // An idle run reads no reactions of issues it didn't list.
    later(&w, clock, 3600);
    const calls = w.gh.calls;
    _ = try w.run(.{});
    const idle = w.gh.calls - calls;
    const calls_full = w.gh.calls;
    _ = try w.run(.{ .full = true });
    try testing.expect(idle < w.gh.calls - calls_full);

    // Deleted on Codeberg: a listing of changes doesn't show it, the full
    // listing a day later does.
    (try w.copy(&w.cb, ids[2])).deleted = true;
    later(&w, clock, 3600);
    _ = try w.run(.{});
    try testing.expect(!(try w.repo.find(w.arena, ids[2])).?.deleted);
    later(&w, clock, 24 * 3600);
    _ = try w.run(.{});
    try testing.expect((try w.repo.find(w.arena, ids[2])).?.deleted);
}

test "mirror: incremental: the daily listing of every issue waits for a run without it" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(67);
    const clock = &w.repo.backend.world.clock;
    const id = (try w.repo.create(w.arena, .{ .title = "Issue" }, .{})).id;
    const later = struct {
        fn by(wd: *World, c: anytype, seconds: i64) void {
            c.now += seconds;
            wd.gh.clock = c.now;
            wd.cb.clock = c.now;
        }
    }.by;
    later(&w, clock, 0);
    _ = try w.run(.{});
    try w.quiet();
    // Deleted on Codeberg, a day on: a hook's run lists only what changed.
    (try w.copy(&w.cb, id)).deleted = true;
    later(&w, clock, 25 * 3600);
    const pages = w.gh.listed;
    _ = try w.run(.{ .incremental = true });
    try testing.expectEqual(pages + 1, w.gh.listed);
    try testing.expect(!(try w.repo.find(w.arena, id)).?.deleted);
    // The scheduled run lists every issue, and finds it.
    _ = try w.run(.{});
    try testing.expect((try w.repo.find(w.arena, id)).?.deleted);

    // One asked for (a copy gone there, two hosts at once) isn't left to
    // it: an incremental run lists every issue then, once.
    const other = (try w.repo.create(w.arena, .{ .title = "Other" }, .{})).id;
    _ = try w.run(.{});
    try w.quiet();
    (try w.copy(&w.cb, other)).deleted = true;
    var store = try state_mod.Store(GitSim).init(w.repo.backend, "codeberg");
    var st = (try store.load(w.arena, null)).?;
    st.relistAll();
    try store.save(w.arena, &st, try w.repo.identity(w.arena, null), "relist\n");
    later(&w, clock, 60);
    _ = try w.run(.{ .incremental = true });
    try testing.expect((try w.repo.find(w.arena, other)).?.deleted);
    try testing.expect(!(try store.load(w.arena, null)).?.relist);
}

test "mirror: a full listing reads a timeline once it moved, comments when there are some" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(68);
    const quiet = try w.gh.openBy("ada", "Quiet", "Nothing happens.");
    const talked = try w.gh.openBy("ada", "Talked about", "Details");
    _ = try w.gh.commentBy(talked, "bob", "Same here");
    _ = try w.run(.{});
    try w.quiet();
    // Nothing moved: no timeline, and no comments of the one with none.
    const timelines = w.gh.timeline_reads;
    const comments = w.gh.comment_reads;
    _ = try w.run(.{ .full = true });
    try testing.expectEqual(timelines, w.gh.timeline_reads);
    try testing.expectEqual(comments + 1, w.gh.comment_reads);
    // Retitled there: its timeline says by whom.
    const g = try w.gh.by(quiet, "bob", .title);
    g.title = "Loud";
    _ = try w.run(.{ .full = true });
    try testing.expectEqual(timelines + 1, w.gh.timeline_reads);
    var found = false;
    for (try w.repo.loadAll(w.arena)) |h| found = found or std.mem.eql(u8, h.title, "Loud");
    try testing.expect(found);
}

test "mirror: full scans see comment edits without an issue timestamp change" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(66);
    const n = try w.gh.openBy("ada", "From GitHub", "Details");
    _ = try w.gh.commentBy(n, "bob", "Before");
    _ = try w.run(.{});
    const issue = w.gh.get(n).?;
    // Some forges leave the parent issue and its comment count unchanged.
    issue.comments.items[0].body = "After";
    _ = try w.run(.{ .full = true });
    const hub = (try w.repo.loadAll(w.arena))[0];
    const comment = for (hub.comments) |c| {
        if (c.kind == .comment) break c;
    } else return error.Missing;
    try testing.expectEqualStrings("After", try comment.currentText(w.arena));
    const copy = try w.copy(&w.cb, hub.id);
    try testing.expectEqualStrings("After", text.strip(copy.comments.items[0].body).text);
}

test "mirror: a marker counts only from the mirror's accounts, now or before" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(66);
    const a = try w.repo.create(w.arena, .{ .title = "Ours" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    // Made here, not sent yet: their IDs are public in refs/issues.
    const b = try w.repo.create(w.arena, .{ .title = "Not sent yet" }, .{});
    const said = try w.repo.comment(w.arena, a.id, .{ .text = "Not sent either" }, .{});
    const a_number = (try w.copy(&w.gh, a.id)).number;
    // eve claims both on GitHub.
    const claim = try std.fmt.allocPrint(
        w.arena,
        "<!-- git-issue:issue={s} -->\nMine now.",
        .{b.id},
    );
    const eve_n = try w.gh.openBy("eve", "Not sent yet", claim);
    const hex = said.tip.hex();
    const claim_c = try std.fmt.allocPrint(
        w.arena,
        "<!-- git-issue:comment={s} -->\nMine too.",
        .{hex.slice()},
    );
    _ = try w.gh.commentBy(a_number, "eve", claim_c);
    const r = try w.run(.{});
    try testing.expectEqual(@as(u32, 2), r.pulled[0].foreign_markers);
    // b got a copy of its own; eve's issue is a new one here, without the
    // marker, and her comment a comment of hers.
    try testing.expect((try w.copy(&w.gh, b.id)).number != eve_n);
    var eves: usize = 0;
    for (try w.repo.loadAll(w.arena)) |h| {
        if (std.mem.eql(u8, h.description, "Mine now.")) eves += 1;
    }
    try testing.expectEqual(@as(usize, 1), eves);
    const here = (try w.repo.find(w.arena, a.id)).?;
    var texts: [2]bool = .{ false, false };
    for (here.comments) |c| if (c.kind == .comment) {
        if (std.mem.find(u8, c.subject, "Mine too.") != null) texts[0] = true;
        if (std.mem.find(u8, c.subject, "Not sent either") != null) texts[1] = true;
    };
    try testing.expect(texts[0] and texts[1]);
    try w.quiet();

    // Sent from a clone: an issue with a UUID new here keeps it; a comment
    // naming a commit not here carries it as X-Sent-Commit.
    const sent_id = "8a1c0000-0000-4000-8000-0000000005e7";
    const sent_body = try std.fmt.allocPrint(
        w.arena,
        "<!-- git-issue:issue={s} -->\nFrom my clone.",
        .{sent_id},
    );
    _ = try w.gh.openBy("eve", "Sent", sent_body);
    const local = "0123456789abcdef0123456789abcdef01234567";
    const sent_c = try std.fmt.allocPrint(
        w.arena,
        "<!-- git-issue:comment={s} -->\nSent too.",
        .{local},
    );
    _ = try w.gh.commentBy(a_number, "eve", sent_c);
    const rs = try w.run(.{});
    try testing.expectEqual(@as(u32, 2), rs.pulled[0].sent);
    const got = (try w.repo.find(w.arena, sent_id)).?;
    try testing.expectEqualStrings("From my clone.", got.description);
    const with_sent = (try w.repo.find(w.arena, a.id)).?;
    var found = false;
    for (with_sent.comments) |cm| if (std.mem.eql(u8, cm.subject, "Sent too.")) {
        found = true;
    };
    try testing.expect(found);
    try w.quiet();

    // Another token, another account: a run writes as it, and what the
    // one before marked is still ours.
    w.gh.account = .{ .login = "mirror-bot-2", .id = 901 };
    _ = try w.repo.create(w.arena, .{ .title = "Sent as the new one" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    const c = try w.repo.create(w.arena, .{ .title = "Made before a crash" }, .{});
    const old = try std.fmt.allocPrint(w.arena, "<!-- git-issue:issue={s} -->\nOld copy.", .{c.id});
    const old_n = try w.gh.openBy("mirror-bot", "Made before a crash", old);
    const r2 = try w.run(.{});
    try testing.expectEqual(@as(u32, 0), r2.pulled[0].foreign_markers);
    try testing.expectEqual(old_n, (try w.copy(&w.gh, c.id)).number);
}

test "mirror: a second marker behind a decoy takes over nothing" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(68);
    const a = try w.repo.create(w.arena, .{ .title = "Ours", .body = "Ada's" }, .{});
    const said = try w.repo.comment(w.arena, a.id, .{ .text = "Ada said" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    // Made here, not sent yet: its UUID is public in refs/issues.
    const b = try w.repo.create(w.arena, .{ .title = "Not sent yet", .body = "B" }, .{});
    const a_number = (try w.copy(&w.gh, a.id)).number;
    // eve hides the real markers behind decoys of her own.
    const claim = try std.fmt.allocPrint(
        w.arena,
        "<!-- git-issue:issue=decoy -->\n<!-- git-issue:issue={s} -->\nMine now.",
        .{b.id},
    );
    const eve_n = try w.gh.openBy("eve", "Not sent yet", claim);
    const hex = said.tip.hex();
    const claim_c = try std.fmt.allocPrint(
        w.arena,
        "<!-- git-issue:comment=decoy -->\n\n<!-- git-issue:comment={s} -->\nMine too.",
        .{hex.slice()},
    );
    const eve_c = try w.gh.commentBy(a_number, "eve", claim_c);
    const r = try w.run(.{});
    try testing.expectEqual(@as(u32, 2), r.pulled[0].foreign_markers);
    try testing.expectEqual(@as(u32, 0), r.pulled[0].unknown_markers);
    try testing.expect((try w.copy(&w.gh, b.id)).number != eve_n);
    var eves: usize = 0;
    for (try w.repo.loadAll(w.arena)) |h| {
        if (std.mem.eql(u8, h.description, "Mine now.")) eves += 1;
    }
    try testing.expectEqual(@as(usize, 1), eves);
    try w.quiet();
    // Her edits change her own issue and comment, not b's or Ada's.
    const mine = try w.gh.by(eve_n, "eve", .body);
    mine.body = "Edited.";
    const c = for (w.gh.get(a_number).?.comments.items) |*c| {
        if (c.id == eve_c) break c;
    } else return error.Missing;
    c.body = "<!-- git-issue:comment=decoy -->\nRewritten.";
    _ = try w.run(.{ .full = true });
    try testing.expectEqualStrings("B", (try w.repo.find(w.arena, b.id)).?.description);
    const here = (try w.repo.find(w.arena, a.id)).?;
    var texts: [2]bool = .{ false, false };
    for (here.comments) |hc| if (hc.kind == .comment) {
        const t = try hc.currentText(w.arena);
        if (hc.oid.eql(said.tip)) texts[0] = std.mem.eql(u8, t, "Ada said");
        if (std.mem.eql(u8, t, "Rewritten.")) texts[1] = true;
    };
    try testing.expect(texts[0] and texts[1]);
}

test "mirror: locks go both ways; a locked issue's new comments wait for the unlock" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(67);
    const a = try w.repo.create(w.arena, .{ .title = "Heated" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    // Locked on GitHub: here, and on Codeberg.
    const n = (try w.copy(&w.gh, a.id)).number;
    try w.gh.lock(w.arena, n, true, "too heated");
    _ = try w.run(.{});
    try testing.expect((try w.repo.find(w.arena, a.id)).?.locked);
    try testing.expect((try w.copy(&w.cb, a.id)).locked);
    try w.quiet();
    // A comment here while locked: held, on both.
    _ = try w.repo.comment(w.arena, a.id, .{ .text = "Behind the lock" }, .{});
    const held = try w.run(.{});
    var waiting: u32 = 0;
    for (held.pushed) |p| for (p.done) |d| {
        waiting += d.comments_held;
    };
    try testing.expectEqual(@as(u32, 2), waiting);
    try testing.expectEqual(@as(usize, 0), (try w.copy(&w.gh, a.id)).comments.items.len);
    // Unlocked here: unlocked there, and the comment goes out.
    _ = try w.repo.edit(w.arena, a.id, .{ .locked = false }, .{});
    _ = try w.run(.{});
    try testing.expect(!(try w.copy(&w.gh, a.id)).locked);
    try testing.expect(!(try w.copy(&w.cb, a.id)).locked);
    try testing.expectEqual(@as(usize, 1), (try w.copy(&w.cb, a.id)).comments.items.len);
    try w.quiet();
}

test "mirror: a comment hidden on GitHub is deleted here and on Codeberg, not there" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(68);
    const a = try w.repo.create(w.arena, .{ .title = "Spammed" }, .{});
    _ = try w.run(.{});
    const n = (try w.copy(&w.gh, a.id)).number;
    _ = try w.gh.commentBy(n, "spammer", "Buy now");
    _ = try w.run(.{});
    try w.quiet();
    try testing.expectEqual(@as(usize, 1), (try w.copy(&w.cb, a.id)).comments.items.len);
    // Hidden on GitHub: a full listing sees it.
    (try w.copy(&w.gh, a.id)).comments.items[0].hidden = true;
    const r = try w.run(.{ .full = true });
    try testing.expectEqual(@as(u32, 1), r.pulled[0].hidden);
    const here = (try w.repo.find(w.arena, a.id)).?;
    var live: usize = 0;
    for (here.comments) |c| live += @intFromBool(c.kind == .comment and !c.deleted);
    try testing.expectEqual(@as(usize, 0), live);
    try testing.expect((try w.copy(&w.cb, a.id)).comments.items[0].deleted);
    try testing.expect(!(try w.copy(&w.gh, a.id)).comments.items[0].deleted);
    try w.quiet();
    // Unhidden: restored here.
    (try w.copy(&w.gh, a.id)).comments.items[0].hidden = false;
    const r2 = try w.run(.{ .full = true });
    try testing.expectEqual(@as(u32, 1), r2.pulled[0].unhidden);
    const back = (try w.repo.find(w.arena, a.id)).?;
    live = 0;
    for (back.comments) |c| live += @intFromBool(c.kind == .comment and !c.deleted);
    try testing.expectEqual(@as(usize, 1), live);
}

test "mirror: hub edits go out; deletes there come in; the mass guard holds" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(52);
    const a = try w.repo.create(w.arena, .{ .title = "Local" }, .{});
    const said = try w.repo.comment(w.arena, a.id, .{ .text = "A note" }, .{});
    _ = said;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), w.gh.count());
    try testing.expectEqual(@as(usize, 1), w.cb.count());
    try w.quiet();
    // Closed here.
    _ = try w.repo.setState(w.arena, a.id, .{ .state = .closed }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(ic.State.closed, (try w.copy(&w.gh, a.id)).state);
    try testing.expectEqual(ic.State.closed, (try w.copy(&w.cb, a.id)).state);
    try w.quiet();
    // The comment deleted on GitHub: gone here and on Codeberg.
    const on_gh = try w.copy(&w.gh, a.id);
    on_gh.comments.items[0].deleted = true;
    on_gh.updated += 10;
    _ = try w.run(.{});
    const hub = (try w.repo.find(w.arena, a.id)).?;
    var live: usize = 0;
    for (hub.comments) |c| live += @intFromBool(c.kind == .comment and !c.deleted);
    try testing.expectEqual(@as(usize, 0), live);
    try testing.expect((try w.copy(&w.cb, a.id)).comments.items[0].deleted);
    try w.quiet();
    // The issue deleted on Codeberg: a listing of changes doesn't show it,
    // a full one does; with the guard at 0, held.
    const on_cb = try w.copy(&w.cb, a.id);
    on_cb.deleted = true;
    _ = try w.run(.{ .max_deletes = 0 });
    try testing.expect(!(try w.repo.find(w.arena, a.id)).?.deleted);
    const held = try w.run(.{ .max_deletes = 0, .full = true });
    try testing.expectEqual(@as(usize, 1), held.held.len);
    try testing.expect(!(try w.repo.find(w.arena, a.id)).?.deleted);
    _ = try w.run(.{ .max_deletes = 0, .confirm = true, .full = true });
    try testing.expect((try w.repo.find(w.arena, a.id)).?.deleted);
}

test "mirror: deletes made here count against max_deletes too" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(64);
    const a = try w.repo.create(w.arena, .{ .title = "One" }, .{});
    const b = try w.repo.create(w.arena, .{ .title = "Two" }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 2), w.cb.count());
    _ = try w.repo.setDeleted(w.arena, a.id, .{}, .{});
    _ = try w.repo.setDeleted(w.arena, b.id, .{}, .{});
    // Two deleted here, the guard at 1: held, on both forges.
    const held = try w.run(.{ .max_deletes = 1 });
    try testing.expectEqual(@as(usize, 4), held.held.len);
    try testing.expectEqual(@as(usize, 2), w.cb.count());
    try testing.expectEqual(ic.State.open, (try w.copy(&w.gh, a.id)).state);
    // Confirmed: they go.
    _ = try w.run(.{ .max_deletes = 1, .confirm = true });
    try testing.expectEqual(@as(usize, 0), w.cb.count());
    try w.quiet();
}

test "mirror: a copy of an issue deleted here is left alone by full runs" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(65);
    w.gh.can_delete = false; // GitHub's API can't
    const a = try w.repo.create(w.arena, .{ .title = "Gone soon" }, .{});
    _ = try w.run(.{});
    _ = try w.repo.setDeleted(w.arena, a.id, .{}, .{});
    _ = try w.run(.{});
    // GitHub's API can't delete: closed with a note, and listed by full runs.
    const on_gh = try w.copy(&w.gh, a.id);
    try testing.expectEqual(ic.State.closed, on_gh.state);
    _ = try w.gh.commentBy(on_gh.number, "bob", "Why closed?");
    on_gh.updated += 5;
    const gw = w.gh.writes;
    _ = try w.run(.{ .full = true });
    _ = try w.run(.{ .full = true });
    try testing.expectEqual(gw, w.gh.writes);
    // Nothing of it comes in.
    var texts: usize = 0;
    for ((try w.repo.find(w.arena, a.id)).?.comments) |c| texts += @intFromBool(c.kind == .comment);
    try testing.expectEqual(@as(usize, 0), texts);
}

test "mirror: a comment's link names its issue; a stale one is repaired by a full run" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(66);
    const n = try w.gh.openBy("ada", "Crash", "");
    const cid = try w.gh.commentBy(n, "bob", "Same here");
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    const on_cb = try w.copy(&w.cb, hub.id);
    const want = try std.fmt.allocPrint(
        w.arena,
        "(https://github.com/acme/app/issues/{d}#issuecomment-{d})",
        .{ n, cid },
    );
    const body = on_cb.comments.items[0].body;
    try testing.expect(std.mem.find(u8, body, want) != null);
    try w.quiet();
    // A copy whose header went stale (as links before the fix were): a full
    // run sees it and writes it again.
    const stale = try std.mem.replaceOwned(u8, w.arena, body, want, "(https://example.org)");
    on_cb.comments.items[0].body = stale;
    on_cb.updated += 5;
    _ = try w.run(.{ .full = true });
    try testing.expect(std.mem.find(u8, on_cb.comments.items[0].body, want) != null);
    try w.quiet();
}

test "mirror: one person behind two addresses is one assignee" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(67);
    const a = try w.repo.create(w.arena, .{
        .title = "Shared",
        .assignees = &.{
            .byEmail("1+ada@users.noreply.github.com"),
            .byEmail("ada@noreply.codeberg.org"),
        },
    }, .{});
    _ = try w.run(.{});
    const on_gh = try w.copy(&w.gh, a.id);
    try testing.expectEqual(@as(usize, 1), on_gh.assignees.len);
    try testing.expectEqualStrings("ada", on_gh.assignees[0]);
    try w.quiet();
}

test "mirror: a url spelled otherwise lists everything once, nothing made twice" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(68);
    const clock = &w.repo.backend.world.clock;
    const later = struct {
        fn by(wd: *World, c: anytype, seconds: i64) void {
            c.now += seconds;
            wd.gh.clock = c.now;
            wd.cb.clock = c.now;
        }
    }.by;
    later(&w, clock, 0);
    const a = try w.repo.create(w.arena, .{ .title = "One" }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), w.cb.count());
    // Hours on, `.gitissuez` says Acme/app: the old records (no instance
    // in them) are acme/app's, and the copy hasn't changed since.
    later(&w, clock, 7200);
    _ = try w.run(.{});
    w.cb.repo.owner = "Acme";
    const r = try w.run(.{});
    try testing.expectEqual(@as(u32, 1), r.pulled[1].linked);
    try testing.expectEqual(@as(usize, 1), w.cb.count());
    _ = try w.copy(&w.cb, a.id);
    try w.quiet();
}

test "mirror: a stopped target does not absorb another target's results" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(58);
    w.gh.me_refused = true;
    const a = try w.repo.create(w.arena, .{ .title = "Local" }, .{});
    // A previous create under a limited token left no known author.
    var store = try state_mod.Store(GitSim).init(w.repo.backend, "github");
    var state: state_mod.State = .{ .url = "github:acme/app", .host = "github.com" };
    try state.addPending(w.arena, .{ .uuid = a.id, .since = 0 });
    const who = try w.repo.identity(w.arena, null);
    try store.save(w.arena, &state, who, "Interrupted create\n");

    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 2), r.pushed.len);
    try testing.expectEqual(.github, r.pushed[0].repository.forge);
    try testing.expectEqual(error.Forbidden, r.pushed[0].stopped.?);
    try testing.expectEqual(@as(u32, 0), r.pushed[0].writes);
    try testing.expectEqual(.forgejo, r.pushed[1].repository.forge);
    try testing.expectEqual(@as(usize, 1), r.pushed[1].count(.created));
    try testing.expectEqual(@as(usize, 1), w.cb.count());
}

test "mirror: a forge that stops the run is among the failures, with its words" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(59);
    // A dry run: its milestones are read first, then the listing.
    w.cb.fail_at = .{ .call = w.cb.calls + 1, .err = error.Network };
    const r = try w.dryRun(.{});
    try testing.expectEqual(error.Network, r.stopped.?);
    try testing.expectEqual(@as(usize, 1), r.failures.len);
    try testing.expectEqualStrings("codeberg", r.failures[0].target);
    try testing.expectEqual(error.Network, r.failures[0].err);
    try testing.expectEqualStrings("injected failure", r.failures[0].problem);
}

test "mirror: a lost create under a token that can't say its account is made again" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(69);
    w.cb.me_refused = true;
    _ = try w.repo.create(w.arena, .{ .title = "First" }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), w.cb.count());
    // The state learned the account from that write. A create whose
    // response was lost, before the forge made it.
    const b = try w.repo.create(w.arena, .{ .title = "Second" }, .{});
    var store = try state_mod.Store(GitSim).init(w.repo.backend, "codeberg");
    var st = (try store.load(w.arena, null)).?;
    try testing.expect(st.account != null);
    try st.addPending(w.arena, .{ .uuid = b.id, .since = 0 });
    try store.save(w.arena, &st, try w.repo.identity(w.arena, null), "Lost create\n");
    const r = try w.run(.{});
    try testing.expect(r.pushed[1].stopped == null);
    try testing.expectEqual(@as(usize, 2), w.cb.count());
    _ = try w.copy(&w.cb, b.id);
    try w.quiet();
}

test "mirror: #n references point at the same issue on every forge" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(53);
    // Codeberg's numbers run behind GitHub's: two pull requests on GitHub.
    _ = try w.gh.addPull("a pull request");
    _ = try w.gh.addPull("another");
    const first = try w.gh.openBy("ada", "First", "The first.");
    const second = try w.gh.openBy("bob", "Second", "Blocks #" ++ "3 here, see `#3` too.");
    try testing.expectEqual(@as(u64, 3), first);
    _ = try w.run(.{});
    const hub = try w.repo.loadAll(w.arena);
    const two = for (hub) |h| {
        if (std.mem.eql(u8, h.title, "Second")) break h;
    } else return error.Missing;
    // The hub's #n are the default's (GitHub's), its forge IDs.
    try testing.expectEqual(@as(?u64, second), World.numberOn(&w.gh, two));
    try testing.expectEqualStrings("Blocks #3 here, see `#3` too.", two.description);
    // On Codeberg, #3 is GitHub's #3's copy there (#1); the code span stays.
    const on_cb = try w.copy(&w.cb, two.id);
    try testing.expectEqualStrings("Blocks #1 here, see `#3` too.", text.strip(on_cb.body).text);
    try w.quiet();
    // A comment on Codeberg naming #1 reaches GitHub as #3.
    _ = try w.cb.commentBy(on_cb.number, "carol", "Same as #1");
    _ = try w.run(.{});
    const on_gh = w.gh.get(second).?;
    const last = on_gh.comments.items[on_gh.comments.items.len - 1].body;
    try testing.expectEqualStrings("Same as #3", text.strip(last).text);
    try w.quiet();
}

test "mirror: a close by a commit naming another issue's number is undone" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(54);
    _ = try w.gh.addPull("a pull request");
    _ = try w.gh.openBy("ada", "Fix the login", "");
    const b = try w.gh.openBy("ada", "Dark mode", "");
    _ = try w.run(.{});
    // On Codeberg numbers run from 1: GitHub's #3 is #2 there, so
    // "Fixes #2" (GitHub's #2, the login) pushed there closes dark mode.
    const hub = try w.repo.loadAll(w.arena);
    const hb = for (hub) |h| {
        if (World.numberOn(&w.gh, h) == b) break h;
    } else return error.Missing;
    const on_cb = try w.copy(&w.cb, hb.id);
    try testing.expectEqual(@as(u64, 2), on_cb.number);
    w.cb.commits = &.{.{ "abc123", "Fix the login form\n\nFixes #2" }};
    const e = try w.cb.by(on_cb.number, "ada", .state);
    e.state = .closed;
    e.closed = e.updated;
    e.events.items[e.events.items.len - 1].commit = "abc123";
    const r = try w.run(.{});
    try testing.expectEqual(@as(u32, 1), r.pulled[1].wrong_closes);
    try testing.expectEqualStrings("open", (try w.repo.find(w.arena, hb.id)).?.state.text());
    try testing.expectEqual(ic.State.open, on_cb.state);
}

test closingRefs {
    var buf: [8]u64 = undefined;
    const named = closingRefs("Fixes #12, closes #3; see #4", &buf);
    try testing.expectEqualSlices(u64, &.{ 12, 3 }, named);
    try testing.expectEqualSlices(u64, &.{}, closingRefs("Refs #12", &buf));
}

test "mirror: priority and workflow state as labels" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(55);
    const a = try w.repo.create(w.arena, .{
        .title = "Urgent",
        .priority = .high,
        .labels = &.{"bug"},
    }, .{});
    _ = try w.run(.{});
    const on_cb = try w.copy(&w.cb, a.id);
    try testing.expectEqual(@as(usize, 2), on_cb.labels.len);
    try testing.expectEqualStrings("priority:high", on_cb.labels[1]);
    try w.quiet();
    // On GitHub someone lowers it, by label.
    const on_gh = try w.copy(&w.gh, a.id);
    const g = try w.gh.by(on_gh.number, "bob", .labels);
    g.labels = &.{ "bug", "priority:low" };
    _ = try w.run(.{});
    const hub = (try w.repo.find(w.arena, a.id)).?;
    try testing.expectEqual(core_fmt.Priority.low, hub.priority.?);
    try testing.expectEqual(@as(usize, 1), hub.labels.len);
    try testing.expectEqualStrings("priority:low", on_cb.labels[1]);
    try w.quiet();
}

test "mirror: people, and @mentions across forges" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(56);
    w.config = try repo_config.parse(w.arena,
        \\[person "ada"]
        \\    name = Ada Lovelace
        \\    email = ada@acme.org
        \\    github = ada
        \\    codeberg = ada-l
    );
    const n = try w.cb.openBy("ada-l", "From Codeberg", "Hi @ada-l and @zed");
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    // One identity: the person's, not Codeberg's noreply address.
    try testing.expectEqualStrings("ada@acme.org", hub.author.email);
    try testing.expectEqualStrings("Hi @ada and zed (Codeberg)", hub.description);
    const on_gh = try w.copy(&w.gh, hub.id);
    try testing.expectEqualStrings("Hi @ada and zed (Codeberg)", text.strip(on_gh.body).text);
    _ = n;
    try w.quiet();
}

/// A host that mirrors: its own clone, the forges shared.
const Host = struct {
    sim: GitSim,
    repo: repo_mod.Repo(GitSim),
    targets: *[2]Mirror(GitSim, FakeForge).Target,

    fn open(arena: Allocator, w: *World, world: *GitSim.World, idx: usize) !*Host {
        const h = try arena.create(Host);
        h.sim = try GitSim.init(arena, world, idx);
        // Each its own IDs: the world's seed gives both the same.
        h.sim.prng = .init(world.seed + idx);
        h.repo = .init(&h.sim);
        h.targets = &w.targets;
        return h;
    }

    /// As `git issue sync origin`: the remote's in, the forges, then `push`.
    fn mirror(h: *Host, arena: Allocator) !Result {
        const s = @import("../engine/sync.zig").Sync(GitSim).fromRepo(h.repo);
        _ = try s.merge(arena, "origin", .{});
        _ = try state_mod.fetchStates(GitSim, arena, &h.sim, "origin", false);
        var m = Mirror(GitSim, FakeForge).init(h.repo, h.targets);
        return m.run(arena, .{});
    }

    /// The states the remote still refuses.
    fn push(h: *Host, arena: Allocator) !usize {
        const s = @import("../engine/sync.zig").Sync(GitSim).fromRepo(h.repo);
        _ = try s.push(arena, "origin", .{});
        const names = [_][]const u8{ "github", "codeberg" };
        return (try state_mod.pushStates(GitSim, arena, &h.sim, "origin", &names)).len;
    }
};

test "mirror: two hosts at once: their states come together, nothing is made twice" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(255);
    const arena = w.arena;
    const config: []const GitSim.World.ConfigEntry = &.{
        .{ .key = "remote.origin.url", .value = "sim:hub" },
    };
    var world: GitSim.World = .{ .seed = 256, .clones = &.{
        .{ .name = "ci", .config = config },
        .{ .name = "desk", .config = config },
        .{ .name = "hub" },
    } };
    const ci = try Host.open(arena, &w, &world, 0);
    const desk = try Host.open(arena, &w, &world, 1);
    const first = try ci.repo.create(arena, .{ .title = "First" }, .{});
    _ = try ci.mirror(arena);
    try testing.expectEqual(@as(usize, 0), try ci.push(arena));
    _ = try desk.mirror(arena);
    try testing.expectEqual(@as(usize, 0), try desk.push(arena));

    // Each runs before it sees what the other did.
    _ = try ci.repo.create(arena, .{ .title = "By CI" }, .{});
    _ = try desk.repo.create(arena, .{ .title = "At the desk" }, .{});
    _ = try desk.repo.comment(arena, first.id, .{ .text = "Seen here too" }, .{});
    _ = try ci.mirror(arena);
    _ = try desk.mirror(arena);
    try testing.expectEqual(@as(usize, 0), try ci.push(arena));
    const ref = state_mod.ref_prefix ++ "github";
    const before = (try desk.sim.resolveRef(ref)).?;
    try testing.expectEqual(@as(usize, 0), try desk.push(arena));
    // This clone's stays its own until it has the other's issues.
    try testing.expect(before.eql((try desk.sim.resolveRef(ref)).?));

    const gw = w.gh.writes;
    const cw = w.cb.writes;
    for (0..2) |_| for ([_]*Host{ desk, ci }) |h| {
        const r = try h.mirror(arena);
        for (r.pulled) |p| try testing.expectEqual(@as(u32, 0), p.imported);
        for (r.pushed) |p| try testing.expectEqual(@as(usize, 0), p.failures.len);
        try testing.expectEqual(@as(usize, 0), try h.push(arena));
    };
    try testing.expectEqual(gw, w.gh.writes);
    try testing.expectEqual(cw, w.cb.writes);
    for ([_]*FakeForge{ &w.gh, &w.cb }) |f| {
        try testing.expectEqual(@as(usize, 3), f.list.items.len);
        var comments: usize = 0;
        for (f.list.items) |i| comments += i.comments.items.len;
        try testing.expectEqual(@as(usize, 1), comments);
    }
    try testing.expectEqual(@as(usize, 3), (try ci.repo.loadAll(arena)).len);
    const same = (try ci.sim.resolveRef(ref)).?.eql((try desk.sim.resolveRef(ref)).?);
    try testing.expect(same);
}

test "mirror: a login a forge writes in another case is the same assignee" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(254);
    const n = try w.gh.openBy("ada", "Crash", "");
    w.gh.get(n).?.assignees = &.{"ada"};
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    const on_cb = try w.copy(&w.cb, hub.id);
    on_cb.assignees = &.{"ADA"};
    on_cb.updated += 5;
    _ = try w.run(.{});
    // Still assigned, here and there, and nothing sent for it again.
    try testing.expectEqual(@as(usize, 1), (try w.repo.find(w.arena, hub.id)).?.assignees.len);
    try testing.expectEqualStrings("ADA", on_cb.assignees[0]);
    try testing.expectEqualStrings("ada", w.gh.get(n).?.assignees[0]);
    try w.quiet();
}

test "mirror: an assignee goes by the same login on the other forge" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(61);
    const n = try w.gh.openBy("ada", "Crash", "");
    w.gh.get(n).?.assignees = &.{"ada"};
    _ = try w.run(.{});
    var hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqual(@as(usize, 1), hub.assignees.len);
    const on_cb = try w.copy(&w.cb, hub.id);
    try testing.expectEqual(@as(usize, 1), on_cb.assignees.len);
    try testing.expectEqualStrings("ada", on_cb.assignees[0]);
    try w.quiet();
    // Unassigned on Codeberg: gone here and on GitHub.
    on_cb.assignees = &.{};
    on_cb.updated += 5;
    _ = try w.run(.{});
    hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqual(@as(usize, 0), hub.assignees.len);
    try testing.expectEqual(@as(usize, 0), w.gh.get(n).?.assignees.len);
    // Assigned there again: one assignee everywhere.
    on_cb.assignees = &.{"ada"};
    on_cb.updated += 5;
    _ = try w.run(.{});
    hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqual(@as(usize, 1), hub.assignees.len);
    try testing.expectEqualStrings("ada", w.gh.get(n).?.assignees[0]);
    // And on GitHub too: still one.
    w.gh.get(n).?.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), (try w.repo.loadAll(w.arena))[0].assignees.len);
    try w.quiet();
}

test "mirror: an assignee goes by [person] logins, without an email" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(62);
    w.cb.collaborators = &.{ "ada-l", "bob", "mirror-bot" };
    w.config = try repo_config.parse(w.arena,
        \\[person "ada"]
        \\    github = ada
        \\    codeberg = ada-l
        \\[person "bob"]
        \\    github = bob
    );
    const n = try w.gh.openBy("ada", "Crash", "");
    w.gh.get(n).?.assignees = &.{ "ada", "bob" };
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqual(@as(usize, 2), hub.assignees.len);
    // Bob's [person] names no login on Codeberg: not guessed.
    const on_cb = try w.copy(&w.cb, hub.id);
    try testing.expectEqual(@as(usize, 1), on_cb.assignees.len);
    try testing.expectEqualStrings("ada-l", on_cb.assignees[0]);
    try w.quiet();
}

test "mirror: copies recorded without their instance are linked again, not made twice" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(63);
    // Records written while IDs named no instance: as Codeberg's.
    const n = try w.gh.openBy("ada", "Crash", "It crashes.");
    _ = try w.gh.commentBy(n, "bob", "Same here");
    const here = try w.repo.create(w.arena, .{ .title = "Here" }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 2), w.cb.count());
    // The same copies, on a self-hosted instance whose state names it (as
    // states did): the old IDs aren't its.
    w.cb.repo.host = "git.example.com";
    var store = try state_mod.Store(GitSim).init(w.repo.backend, "codeberg");
    var st = (try store.load(w.arena, null)).?;
    st.host = "git.example.com";
    try store.save(w.arena, &st, try w.repo.identity(w.arena, null), "host\n");
    // A dry run says so: linked, nothing to make.
    const dry = try w.dryRun(.{ .full = true });
    try testing.expectEqual(@as(u32, 2), dry.pulled[1].linked);
    try testing.expectEqual(@as(usize, 0), dry.pushed[1].count(.created));
    const r = try w.run(.{ .full = true });
    try testing.expectEqual(@as(u32, 2), r.pulled[1].linked);
    try testing.expectEqual(@as(usize, 2), w.cb.count());
    const hub = for (try w.repo.loadAll(w.arena)) |h| {
        if (std.mem.eql(u8, h.title, "Crash")) break h;
    } else return error.Missing;
    try testing.expectEqual(@as(usize, 1), (try w.copy(&w.cb, hub.id)).comments.items.len);
    var found = false;
    for (hub.provider_ids) |pid| found = found or w.cb.repo.numberOf(pid) != null;
    try testing.expect(found);
    // A copy elsewhere links the instance, not the old record.
    const here_gh = try w.copy(&w.gh, here.id);
    const header = text.headerOf(here_gh.body);
    const own = "https://git.example.com/acme/app/issues/";
    try testing.expect(std.mem.find(u8, header, own) != null);
    try testing.expect(std.mem.find(u8, header, "codeberg.org") == null);
    try w.quiet();
}

test "mirror: issues already on both forges are paired, not doubled" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(57);
    // GitHub has two issues; Codeberg is a migrated copy (numbers kept)
    // plus one made by hand with the same title as GitHub's second.
    const a = try w.gh.openBy("ada", "Crash", "It crashes.");
    _ = try w.gh.commentBy(a, "bob", "Same here");
    const b = try w.gh.openBy("bob", "Dark mode", "Please.");
    w.cb.original_url = "https://github.com/acme/app.git";
    const ca = try w.cb.openBy("ada", "Crash", "It crashes.");
    _ = try w.cb.commentBy(ca, "bob", "Same here");
    try testing.expectEqual(a, ca);
    // #2 there: made by hand, not GitHub's #2.
    _ = try w.cb.openBy("carol", "Other", "Only on Codeberg.");
    w.cb.clock = w.gh.list.items[1].created; // the same minute as GitHub's #2
    const cb_b = try w.cb.openBy("carol", "Dark mode", "Please!");
    const r = try w.run(.{});
    // The migrated copy (#1) is linked; "Dark mode" (#2 there) is proposed.
    try testing.expectEqual(@as(u32, 1), r.pulled[1].proposed);
    const hub = try w.repo.loadAll(w.arena);
    // Crash, Dark mode, Other.
    try testing.expectEqual(@as(usize, 3), hub.len);
    try testing.expectEqual(@as(usize, 3), w.cb.count());
    const crash = for (hub) |h| {
        if (std.mem.eql(u8, h.title, "Crash")) break h;
    } else return error.Missing;
    var texts: usize = 0;
    for (crash.comments) |c| texts += @intFromBool(c.kind == .comment);
    try testing.expectEqual(@as(usize, 1), texts);
    // Confirm the saved proposal even after the forge's title changes.
    const candidate = try w.cb.by(cb_b, "carol", .title);
    candidate.title = "Night colours";
    _ = try w.run(.{ .link = true });
    try testing.expectEqual(@as(usize, 3), w.cb.count());
    try testing.expectEqual(@as(usize, 3), w.gh.count());
    const dark = for (try w.repo.loadAll(w.arena)) |h| {
        const source = h.origin_provider_id orelse continue;
        if (w.gh.repo.numberOf(source) == b) break h;
    } else return error.Missing;
    try testing.expectEqual(cb_b, (try w.copy(&w.cb, dark.id)).number);
    try w.quiet();
}

test "mirror: reactions" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(58);
    const n = try w.gh.openBy("ada", "Nice idea", "");
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    const on_cb = try w.copy(&w.cb, hub.id);
    // bob likes it on GitHub: it is his here, and the bot's on Codeberg.
    try w.gh.reactBy(n, null, "bob", "heart");
    w.gh.get(n).?.updated += 5;
    _ = try w.run(.{});
    const after = (try w.repo.find(w.arena, hub.id)).?;
    try testing.expectEqual(@as(usize, 1), after.reactions.len);
    try testing.expectEqualStrings(":heart:", after.reactions[0].emoji);
    try testing.expectEqual(@as(usize, 1), on_cb.reactions.items.len);
    try testing.expectEqualStrings("mirror-bot", on_cb.reactions.items[0].login);
    // GitHub shows bob's own; the bot adds nothing there.
    try testing.expectEqual(@as(usize, 1), w.gh.get(n).?.reactions.items.len);
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), on_cb.reactions.items.len);
    // bob takes it back: gone here, and the bot's on Codeberg too.
    w.gh.get(n).?.reactions.clearRetainingCapacity();
    w.gh.get(n).?.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), (try w.repo.find(w.arena, hub.id)).?.reactions.len);
    try testing.expectEqual(@as(usize, 0), on_cb.reactions.items.len);
}

test "mirror: a reaction refused there, or on a comment deleted there, fails alone" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(230);
    const n = try w.gh.openBy("ada", "Nice idea", "");
    const c = try w.gh.commentBy(n, "bob", "Me too");
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    const on_cb = try w.copy(&w.cb, hub.id);
    // carol likes the comment and the issue; Codeberg doesn't allow hearts.
    w.cb.refused_reaction = "heart";
    try w.gh.reactBy(n, c, "carol", "heart");
    try w.gh.reactBy(n, null, "carol", "rocket");
    w.gh.get(n).?.updated += 5;
    for (0..2) |_| {
        const r = try w.run(.{});
        try testing.expectEqual(@as(usize, 1), r.failures.len);
        try testing.expect(r.failures[0].refused);
        try testing.expectEqual(error.Forbidden, r.failures[0].err);
        try testing.expectEqual(@as(usize, 1), on_cb.reactions.items.len);
        try testing.expectEqualStrings("rocket", on_cb.reactions.items[0].content);
    }
    // The comment deleted on GitHub: gone here and on Codeberg, its
    // reactions with it, and nothing fails.
    for (w.gh.get(n).?.comments.items) |*x| x.deleted = true;
    w.gh.get(n).?.updated += 5;
    for (0..2) |_| {
        try testing.expectEqual(@as(usize, 0), (try w.run(.{ .full = true })).failures.len);
    }
}

test "mirror: a token that can't say its account learns it from its writes" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(74);
    // Codeberg's token is limited to the repository: /user is refused.
    w.cb.me_refused = true;
    const a = try w.repo.create(w.arena, .{ .title = "First" }, .{});
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    const on_cb = try w.copy(&w.cb, a.id);
    try testing.expectEqualStrings("mirror-bot", on_cb.author);
    // The account is remembered: its copies are its own, nothing doubles.
    var store = try state_mod.Store(GitSim).init(w.repo.backend, "codeberg");
    const st = (try store.load(w.arena, null)).?;
    try testing.expectEqualStrings("mirror-bot", st.account.?.login);
    try w.quiet();
    try testing.expectEqual(@as(usize, 1), w.cb.count());
    // A copy it made whose record a stopped run didn't write: its own, by
    // the account the state knows, so linked and not imported.
    const b = try w.repo.create(w.arena, .{ .title = "Second" }, .{});
    const body = try std.fmt.allocPrint(w.arena, "<!-- git-issue:issue={s} -->\nSecond", .{b.id});
    const orphan = try w.cb.openBy("mirror-bot", "Second", body);
    const r2 = try w.run(.{});
    try testing.expectEqual(@as(u32, 0), r2.pulled[1].imported);
    try testing.expectEqual(orphan, (try w.copy(&w.cb, b.id)).number);
    try testing.expectEqual(@as(usize, 2), w.cb.count());
    // Reactions go too, as the account the writes named.
    const n = (try w.copy(&w.gh, a.id)).number;
    try w.gh.reactBy(n, null, "bob", "heart");
    w.gh.get(n).?.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), on_cb.reactions.items.len);
    try testing.expectEqualStrings("mirror-bot", on_cb.reactions.items[0].login);
}

test "mirror: sub-issues and blockers; on Forgejo a parent depends on its child" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(59);
    const a = try w.gh.openBy("ada", "Epic", "");
    const b = try w.gh.openBy("ada", "Blocked", "");
    const c = try w.gh.openBy("ada", "Step", "");
    _ = try w.run(.{});
    try w.quiet();
    var ids: [3][]const u8 = undefined;
    for (try w.repo.loadAll(w.arena)) |h| {
        const num = World.numberOn(&w.gh, h).?;
        const k: usize = if (num == a) 0 else if (num == b) 1 else 2;
        ids[k] = h.id;
    }
    const ca = (try w.copy(&w.cb, ids[0])).number;
    const cc = (try w.copy(&w.cb, ids[2])).number;
    const cbb = (try w.copy(&w.cb, ids[1])).number;

    // On GitHub: b is blocked by a, c is a's sub-issue.
    try w.gh.get(b).?.blockers.append(w.gh.gpa, a);
    w.gh.get(b).?.updated += 5;
    try w.gh.get(a).?.kids.append(w.gh.gpa, c);
    w.gh.get(a).?.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqualStrings(ids[0], (try w.repo.find(w.arena, ids[1])).?.blocked_by[0]);
    try testing.expectEqualStrings(ids[0], (try w.repo.find(w.arena, ids[2])).?.parent.?);
    try testing.expectEqualSlices(u64, &.{ca}, w.cb.get(cbb).?.blockers.items);
    // The parent depends on its child there, which isn't a blocker here.
    try testing.expectEqualSlices(u64, &.{cc}, w.cb.get(ca).?.blockers.items);
    try testing.expectEqual(@as(usize, 0), (try w.repo.find(w.arena, ids[0])).?.blocked_by.len);
    _ = try w.run(.{});
    try w.quiet();

    // Codeberg drops the blocker: gone here and on GitHub.
    w.cb.get(cbb).?.blockers.clearRetainingCapacity();
    w.cb.get(cbb).?.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), (try w.repo.find(w.arena, ids[1])).?.blocked_by.len);
    try testing.expectEqual(@as(usize, 0), w.gh.get(b).?.blockers.items.len);
    _ = try w.run(.{});
    try w.quiet();

    // Here c leaves its parent: off both forges.
    _ = try w.repo.edit(w.arena, ids[2], .{ .parent = .clear }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), w.gh.get(a).?.kids.items.len);
    try testing.expectEqual(@as(usize, 0), w.cb.get(ca).?.blockers.items.len);
    try testing.expect((try w.repo.find(w.arena, ids[2])).?.parent == null);
    _ = try w.run(.{});
    try w.quiet();
}

test "mirror: Forgejo blockers imported, then parented here, keep their dependency" {
    // 4748a2c: Forgejo answers 500 to a dependency it has; every run sent it again.
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(227);
    const e = try w.cb.openBy("ada", "Epic", "");
    const a = try w.cb.openBy("ada", "Step A", "");
    const b = try w.cb.openBy("ada", "Step B", "");
    try w.cb.get(e).?.blockers.appendSlice(w.cb.gpa, &.{ a, b });
    _ = try w.run(.{});
    try w.quiet();
    var ids: [3][]const u8 = undefined;
    for (try w.repo.loadAll(w.arena)) |h| {
        const num = World.numberOn(&w.cb, h).?;
        ids[if (num == e) 0 else if (num == a) 1 else 2] = h.id;
    }
    try testing.expectEqual(@as(usize, 2), (try w.repo.find(w.arena, ids[0])).?.blocked_by.len);

    // Parented here: the dependencies there are the children's already.
    for (ids[1..]) |id| _ = try w.repo.edit(w.arena, id, .{ .parent = .{ .set = ids[0] } }, .{});
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqualSlices(u64, &.{ a, b }, w.cb.get(e).?.blockers.items);
    // The hub has both, and so has GitHub.
    const ge = w.gh.get((try w.copy(&w.gh, ids[0])).number).?;
    try testing.expectEqual(@as(usize, 2), ge.kids.items.len);
    try testing.expectEqual(@as(usize, 2), ge.blockers.items.len);
    try w.quiet();

    // A leaves its parent here, still blocking it: the dependency stays.
    _ = try w.repo.edit(w.arena, ids[1], .{ .parent = .clear }, .{});
    try testing.expectEqual(@as(usize, 0), (try w.run(.{})).failures.len);
    try testing.expectEqualSlices(u64, &.{ a, b }, w.cb.get(e).?.blockers.items);
    try w.quiet();
    // Read there again, the dependencies change nothing here.
    w.cb.get(e).?.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 2), (try w.repo.find(w.arena, ids[0])).?.blocked_by.len);
    try testing.expect((try w.repo.find(w.arena, ids[1])).?.parent == null);
    try testing.expectEqualStrings(ids[0], (try w.repo.find(w.arena, ids[2])).?.parent.?);
    try w.quiet();

    // Deleted on Forgejo, B's dependency was its blocker and its parent.
    const deps = &w.cb.get(e).?.blockers;
    _ = deps.orderedRemove(std.mem.findScalar(u64, deps.items, b).?);
    w.cb.get(e).?.updated += 5;
    _ = try w.run(.{});
    const unblocked = (try w.repo.find(w.arena, ids[0])).?;
    try testing.expectEqual(@as(usize, 1), unblocked.blocked_by.len);
    try testing.expect((try w.repo.find(w.arena, ids[2])).?.parent == null);
    try testing.expectEqualSlices(u64, &.{a}, w.cb.get(e).?.blockers.items);
    try testing.expectEqual(@as(usize, 1), ge.blockers.items.len);
    try testing.expectEqual(@as(usize, 0), ge.kids.items.len);
    try w.quiet();

    // B back here, as blocker and child: a dry run lists the writes and
    // sends none, and the run sends those.
    _ = try w.repo.edit(w.arena, ids[0], .{ .add_blocked_by = &.{ids[2]} }, .{});
    _ = try w.repo.edit(w.arena, ids[2], .{ .parent = .{ .set = ids[0] } }, .{});
    const gw = w.gh.writes;
    const cw = w.cb.writes;
    const dry = try w.dryRun(.{});
    try testing.expectEqual(gw, w.gh.writes);
    try testing.expectEqual(cw, w.cb.writes);
    var on_cb: usize = 0;
    for (dry.links) |l| if (std.mem.eql(u8, l.target, "codeberg")) {
        on_cb += 1;
        try testing.expectEqual(e, l.number);
        try testing.expectEqual(b, l.other);
        try testing.expect(l.add);
    };
    try testing.expectEqual(@as(usize, 1), on_cb);
    try testing.expectEqual(@as(usize, 3), dry.links.len);
    const real = try w.run(.{});
    try testing.expectEqual(dry.links.len, real.links.len);
    try testing.expectEqualSlices(u64, &.{ a, b }, w.cb.get(e).?.blockers.items);
    try w.quiet();
}

test "mirror: a relation there already, or gone already, is done; a refused one fails alone" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(228);
    const a = try w.gh.openBy("ada", "Epic", "");
    const b = try w.gh.openBy("ada", "Blocked", "");
    const c = try w.gh.openBy("ada", "Other", "");
    try w.gh.get(b).?.blockers.append(w.gh.gpa, c);
    _ = try w.run(.{});
    try w.quiet();
    var ids: [3][]const u8 = undefined;
    for (try w.repo.loadAll(w.arena)) |h| {
        const num = World.numberOn(&w.gh, h).?;
        ids[if (num == a) 0 else if (num == b) 1 else 2] = h.id;
    }
    // On GitHub, unseen (its time and count unmoved), c's blocker became
    // a's; here too. The snapshot says c: removing c and adding a both fail.
    w.gh.get(b).?.blockers.items[0] = a;
    _ = try w.repo.edit(w.arena, ids[1], .{
        .add_blocked_by = &.{ids[0]},
        .remove_blocked_by = &.{ids[2]},
    }, .{});
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqualSlices(u64, &.{a}, w.gh.get(b).?.blockers.items);
    try w.quiet();

    // A cycle made there: the hub refuses it, and the same run takes it
    // off there.
    try w.gh.get(a).?.blockers.append(w.gh.gpa, b);
    w.gh.get(a).?.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), w.gh.get(a).?.blockers.items.len);
    try w.quiet();

    // Down there (a 502, and no answer to the read back): not refused,
    // and the next run sends it.
    w.gh.links_down = true;
    _ = try w.repo.edit(w.arena, ids[1], .{ .add_blocked_by = &.{ids[2]} }, .{});
    const down = try w.run(.{});
    var link_failures: usize = 0;
    for (down.failures) |f| if (f.err == error.BadResponse) {
        try testing.expect(!f.refused);
        link_failures += 1;
    };
    try testing.expect(link_failures > 0);
    w.gh.links_down = false;
    _ = try w.run(.{});
    try testing.expectEqualSlices(u64, &.{ a, c }, w.gh.get(b).?.blockers.items);
    _ = try w.repo.edit(w.arena, ids[1], .{ .remove_blocked_by = &.{ids[2]} }, .{});
    _ = try w.run(.{});
    try w.quiet();

    // GitHub refuses a sub-issue (its limit): only that fails, every run,
    // and goes once it takes it.
    w.gh.max_kids = 0;
    _ = try w.repo.edit(w.arena, ids[2], .{ .parent = .{ .set = ids[0] } }, .{});
    for (0..2) |_| {
        const refused = try w.run(.{});
        try testing.expectEqual(@as(usize, 1), refused.failures.len);
        try testing.expect(refused.failures[0].refused);
        try testing.expectEqual(error.Rejected, refused.failures[0].err);
        try testing.expectEqual(@as(usize, 0), w.gh.get(a).?.kids.items.len);
    }
    w.gh.max_kids = null;
    try testing.expectEqual(@as(usize, 0), (try w.run(.{})).failures.len);
    try testing.expectEqualSlices(u64, &.{c}, w.gh.get(a).?.kids.items);
    try w.quiet();
}

test "mirror: a write to an issue gone there makes the next run list everything" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(229);
    const made = try w.repo.create(w.arena, .{ .title = "Doomed" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    // Deleted on GitHub: a listing of changes doesn't show it.
    (try w.copy(&w.gh, made.id)).deleted = true;
    _ = try w.repo.edit(w.arena, made.id, .{ .title = "Doomed, edited" }, .{});
    const failed = try w.run(.{});
    var not_found: usize = 0;
    for (failed.pushed) |p| for (p.failures) |f| {
        not_found += @intFromBool(f.err == error.NotFound);
    };
    try testing.expectEqual(@as(usize, 1), not_found);
    // The next run lists everything, takes the delete in, and is clean.
    const r = try w.run(.{});
    for (r.pushed) |p| try testing.expectEqual(@as(usize, 0), p.failures.len);
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expect((try w.repo.find(w.arena, made.id)).?.deleted);
}

test "mirror: a label the hub can't take, from a forge, is left there; the issue isn't held" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(232);
    const n = try w.gh.openBy("ada", "Labelled", "");
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    w.gh.get(n).?.labels = &.{ "a,b", "ok" };
    w.gh.get(n).?.updated += 5;
    for (0..2) |_| {
        const r = try w.run(.{});
        try testing.expectEqual(@as(usize, 0), r.held.len);
        try testing.expectEqual(@as(usize, 0), r.failures.len);
    }
    const labels = (try w.repo.find(w.arena, hub.id)).?.labels;
    try testing.expectEqual(@as(usize, 1), labels.len);
    try testing.expectEqualStrings("ok", labels[0]);
    // Left there, also when the hub's labels change; and by an import.
    const there = w.gh.get(n).?;
    try testing.expectEqual(@as(usize, 2), there.labels.len);
    _ = try w.repo.edit(w.arena, hub.id, .{
        .add_labels = &.{"new"},
        .remove_labels = &.{"ok"},
    }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 2), there.labels.len);
    try testing.expect(contains(there.labels, "a,b") and contains(there.labels, "new"));
    const m = try w.gh.openBy("ada", "Imported", "");
    w.gh.get(m).?.labels = &.{ "c,d", "ok" };
    _ = try w.run(.{});
    try w.quiet();
    try testing.expect(contains(w.gh.get(m).?.labels, "c,d"));
    // Taken off there: gone, nothing sends it back.
    there.labels = &.{"new"};
    there.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), there.labels.len);
    try w.quiet();
}

test "mirror: labels from a forge the hub has no room for are left there" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(248);
    w.repo.limits.max_labels = 2;
    const n = try w.gh.openBy("ada", "Labelled", "");
    w.gh.get(n).?.labels = &.{ "a", "b" };
    _ = try w.run(.{});
    const hub = (try w.repo.loadAll(w.arena))[0];
    const there = w.gh.get(n).?;
    // c and d don't fit; b, taken off there, goes here all the same.
    there.labels = &.{ "a", "c", "d" };
    there.updated += 5;
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(@as(usize, 3), there.labels.len);
    const here = (try w.repo.find(w.arena, hub.id)).?.labels;
    try testing.expectEqual(@as(usize, 1), here.len);
    try testing.expectEqualStrings("a", here[0]);
    try w.quiet();
    // A label here goes there beside them. One of them added here is the
    // hub's from then on, so it goes there when it is taken off here.
    _ = try w.repo.edit(w.arena, hub.id, .{ .add_labels = &.{"c"} }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 3), there.labels.len);
    _ = try w.repo.edit(w.arena, hub.id, .{ .remove_labels = &.{ "a", "c" } }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), there.labels.len);
    try testing.expectEqualStrings("d", there.labels[0]);
    try w.quiet();
}

test "mirror: an epic closed with its children, or freed of its blocker, closes in one run" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(249);
    // The older go first: each is closed while what it waits for is open there.
    const epic = try w.repo.create(w.arena, .{ .title = "Epic" }, .{});
    const part = try w.repo.create(w.arena, .{ .title = "Part", .parent = epic.id }, .{});
    const step = try w.repo.create(w.arena, .{ .title = "Step", .parent = part.id }, .{});
    const other = try w.repo.create(w.arena, .{ .title = "Other" }, .{});
    const freed = try w.repo.create(w.arena, .{
        .title = "Freed",
        .blocked_by = &.{other.id},
    }, .{});
    _ = try w.run(.{});
    try w.quiet();
    _ = try w.repo.edit(w.arena, freed.id, .{ .remove_blocked_by = &.{other.id} }, .{});
    for ([_][]const u8{ step.id, part.id, epic.id, freed.id }) |id| {
        _ = try w.repo.setState(w.arena, id, .{ .state = .closed, .reason = "completed" }, .{});
    }
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    for (r.pushed) |p| try testing.expectEqual(@as(usize, 0), p.failures.len);
    for ([_][]const u8{ step.id, part.id, epic.id, freed.id }) |id| {
        try testing.expectEqual(ic.State.closed, (try w.copy(&w.cb, id)).state);
    }
    try w.quiet();
}

test "mirror: a failure behind a refusal is the issue's, with its words" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(250);
    const a = try w.repo.create(w.arena, .{ .title = "Waits" }, .{});
    _ = try w.run(.{});
    // A dependency the hub doesn't know, so the close is refused; then a
    // comment meets an outage.
    const there = try w.copy(&w.cb, a.id);
    const other = try w.cb.openBy("ada", "Elsewhere", "");
    _ = try w.run(.{});
    try there.blockers.append(w.cb.gpa, other);
    _ = try w.repo.setState(w.arena, a.id, .{ .state = .closed, .reason = "completed" }, .{});
    _ = try w.repo.comment(w.arena, a.id, .{ .text = "boom" }, .{});
    w.cb.fail_comment = "boom";
    const r = try w.run(.{});
    const failures = r.pushed[1].failures;
    try testing.expectEqual(@as(usize, 1), failures.len);
    try testing.expectEqual(error.BadResponse, failures[0].err);
    try testing.expect(!failures[0].refused);
    try testing.expectEqualStrings("answered 502", failures[0].problem);
    // The outage over, the refusal is left, in the forge's words.
    w.cb.fail_comment = null;
    const refused = (try w.run(.{})).pushed[1].failures;
    try testing.expectEqual(@as(usize, 1), refused.len);
    try testing.expect(refused[0].refused);
    try testing.expect(std.mem.startsWith(u8, refused[0].problem, "cannot close this issue"));
}

test "mirror: a refused issue is said once, however many passes the push takes" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(251);
    const step = try w.repo.create(w.arena, .{ .title = "Step" }, .{});
    const epic = try w.repo.create(w.arena, .{
        .title = "Epic",
        .blocked_by = &.{step.id},
    }, .{});
    _ = try w.run(.{});
    _ = try w.repo.setState(w.arena, epic.id, .{ .state = .closed, .reason = "completed" }, .{});
    // A new issue: its copies link each other in a second pass.
    _ = try w.repo.create(w.arena, .{ .title = "New" }, .{});
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.pushed[0].failures.len);
    try testing.expectEqual(@as(usize, 1), r.pushed[1].failures.len);
}

test "mirror: a milestone a forge refuses is a refusal, named; the others go" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(252);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    _ = try cat.create(w.arena, .{ .name = "bad" }, .{});
    _ = try cat.create(w.arena, .{ .name = "good" }, .{});
    w.gh.refused_milestone = "bad";
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), r.failures.len);
    try testing.expect(r.failures[0].refused);
    try testing.expectEqualStrings("milestone bad: title refused", r.failures[0].problem);
    try testing.expect(w.gh.milestoneBy("good") != null);
    try testing.expectEqual(@as(usize, 2), w.cb.ms.items.len);
}

test "mirror: `Sprint (2)` is a name of its own while one milestone has `Sprint`" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(253);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    // Renamed here to the bare name, and there to a numbered one: both go.
    const s = try cat.create(w.arena, .{ .name = "Sprint (2)" }, .{});
    _ = try w.run(.{});
    _ = try cat.edit(w.arena, s.id, .{ .name = "Sprint" }, .{});
    _ = try w.run(.{});
    for ([_]*FakeForge{ &w.gh, &w.cb }) |f| {
        try testing.expectEqualStrings("Sprint", f.ms.items[0].title);
    }
    try w.gh.editMilestone(w.arena, w.gh.ms.items[0].id, .{ .title = "Sprint (3)" });
    _ = try w.run(.{});
    try testing.expectEqualStrings("Sprint (3)", (try cat.find(w.arena, s.id)).?.name);
    try testing.expectEqualStrings("Sprint (3)", w.cb.ms.items[0].title);
    // A forge's `Release (2)` isn't this repository's new `Release`.
    _ = try cat.create(w.arena, .{ .name = "Release", .description = "ours" }, .{});
    _ = try w.gh.createMilestone(w.arena, .{ .title = "Release (2)", .description = "theirs" });
    _ = try w.run(.{});
    try testing.expectEqualStrings("theirs", w.gh.milestoneBy("Release (2)").?.description);
    try testing.expectEqualStrings("ours", w.gh.milestoneBy("Release").?.description);
    try testing.expectEqual(@as(usize, 3), (try cat.list(w.arena)).len);
    try w.quiet();
    // Two of one name, and the first renamed: the second gets it there.
    const first = try cat.create(w.arena, .{ .name = "v2" }, .{});
    const second = try cat.create(w.arena, .{ .name = "v2", .allow_taken_name = true }, .{});
    _ = try w.run(.{});
    try testing.expect(w.gh.milestoneBy("v2 (2)") != null);
    _ = try cat.edit(w.arena, first.id, .{ .name = "v1.9" }, .{});
    for (0..2) |_| _ = try w.run(.{});
    try testing.expect(w.gh.milestoneBy("v1.9") != null and w.gh.milestoneBy("v2") != null);
    try testing.expect(w.gh.milestoneBy("v2 (2)") == null);
    try testing.expectEqualStrings("v2", (try cat.find(w.arena, second.id)).?.name);
    try w.quiet();
}

test "mirror: two milestones with one name go as v2 and v2 (2), and stay so" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(233);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    // Two clones each made a v2 (the catalog refuses a second one itself).
    const first = try cat.create(w.arena, .{ .name = "v2" }, .{});
    const second = try cat.create(w.arena, .{ .name = "v2", .allow_taken_name = true }, .{});
    _ = try cat.create(w.arena, .{ .name = "v3" }, .{});
    const made = try w.repo.create(w.arena, .{
        .title = "In the second",
        .milestone = .linked(second.id),
    }, .{});
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    // Every forge alike: GitHub would refuse the title, Forgejo's issues
    // would name either.
    for ([_]*FakeForge{ &w.gh, &w.cb }) |f| {
        try testing.expectEqual(@as(usize, 3), f.ms.items.len);
        try testing.expect(f.milestoneBy("v2") != null);
        try testing.expect(f.milestoneBy("v2 (2)") != null);
        try testing.expect(f.milestoneBy("v3") != null);
        try testing.expectEqualStrings("v2 (2)", (try w.copy(f, made.id)).milestone.?);
    }
    try w.quiet();
    // Nothing renamed here, and the issue keeps its link.
    try testing.expectEqualStrings("v2", (try cat.find(w.arena, first.id)).?.name);
    try testing.expectEqualStrings("v2", (try cat.find(w.arena, second.id)).?.name);
    try testing.expectEqualStrings(second.id, (try w.repo.find(w.arena, made.id)).?.milestone_id.?);
    // The mirror states lost: paired again, nothing doubled, whatever
    // order the forge lists them in (GitHub's is by due date).
    try w.dropStates();
    std.mem.reverse(contract_ms, w.gh.ms.items);
    const gw = w.gh.writes;
    _ = try w.run(.{});
    try testing.expectEqual(gw, w.gh.writes);
    try w.quiet();
    try testing.expectEqual(@as(usize, 3), (try cat.list(w.arena)).len);
    for ([_]*FakeForge{ &w.gh, &w.cb }) |f| try testing.expectEqual(@as(usize, 3), f.ms.items.len);
    try testing.expectEqualStrings("v2 (2)", (try w.copy(&w.gh, made.id)).milestone.?);
}

const contract_ms = @import("../import/contract.zig").Milestone;

test "mirror: a retired milestone never sent doesn't take a forge's `name (2)`" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(244);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    const old = try cat.create(w.arena, .{ .name = "Sprint" }, .{});
    _ = try cat.edit(w.arena, old.id, .{ .status = .retired }, .{});
    _ = try w.gh.createMilestone(w.arena, .{ .title = "Sprint (2)", .description = "" });
    _ = try w.run(.{});
    try w.quiet();
    try testing.expectEqual(ic.State.open, w.gh.milestoneBy("Sprint (2)").?.state);
    const status = (try cat.find(w.arena, old.id)).?.status;
    try testing.expectEqual(fields_fmt.MilestoneStatus.retired, status);
}

test "mirror: a retired milestone and a new one with its name, paired again after a lost state" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(240);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    const old = try cat.create(w.arena, .{ .name = "v1" }, .{});
    _ = try w.run(.{});
    _ = try cat.edit(w.arena, old.id, .{ .status = .retired }, .{});
    const new = try cat.create(w.arena, .{ .name = "v1" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    try testing.expect(w.gh.milestoneBy("v1 (2)") != null);
    try w.dropStates();
    _ = try w.run(.{});
    try w.quiet();
    try testing.expectEqual(@as(usize, 2), (try cat.list(w.arena)).len);
    try testing.expectEqual(@as(usize, 2), w.gh.ms.items.len);
    // Each kept its own: the old one closed there, the new one open.
    try testing.expectEqual(ic.State.closed, w.gh.milestoneBy("v1").?.state);
    try testing.expectEqual(ic.State.open, w.gh.milestoneBy("v1 (2)").?.state);
    const Status = fields_fmt.MilestoneStatus;
    try testing.expectEqual(Status.retired, (try cat.find(w.arena, old.id)).?.status);
    try testing.expectEqual(Status.open, (try cat.find(w.arena, new.id)).?.status);
}

test "mirror: a name a retired milestone has there, or a rename onto one, takes a free title" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(234);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    const old = try cat.create(w.arena, .{ .name = "v1" }, .{});
    _ = try w.run(.{});
    _ = try cat.edit(w.arena, old.id, .{ .status = .retired }, .{});
    // Retired, its name is free here, not on GitHub, which keeps it closed.
    const new = try cat.create(w.arena, .{ .name = "v1" }, .{});
    var r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(ic.State.closed, w.gh.milestoneBy("v1").?.state);
    try testing.expectEqual(ic.State.open, w.gh.milestoneBy("v1 (2)").?.state);
    try w.quiet();
    // GitHub refuses a rename onto a title it has, too.
    const there = w.gh.milestoneBy("v1 (2)").?.id;
    try testing.expectError(error.Rejected, w.gh.editMilestone(w.arena, there, .{ .title = "v1" }));
    // A rename here gets the name, or a fresh free title for it.
    const other = try cat.create(w.arena, .{ .name = "v5" }, .{});
    _ = try w.run(.{});
    const v5 = w.gh.milestoneBy("v5").?.id;
    _ = try cat.edit(w.arena, new.id, .{ .name = "v4" }, .{});
    _ = try cat.edit(w.arena, other.id, .{ .name = "v1" }, .{});
    r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(there, w.gh.milestoneBy("v4").?.id);
    try testing.expectEqual(ic.State.closed, w.gh.milestoneBy("v1").?.state);
    for (w.gh.ms.items) |m| if (m.id == v5) {
        try testing.expect(std.mem.startsWith(u8, m.title, "v1 ("));
    };
    try testing.expectEqual(@as(usize, 3), w.gh.ms.items.len);
    try w.quiet();
    try testing.expectEqualStrings("v1", (try cat.find(w.arena, other.id)).?.name);
}

test "mirror: a forge's two milestones with one name come in as two, apart on the others" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(235);
    // Forgejo takes a second title.
    for (0..2) |_| {
        try w.cb.ms.append(w.cb.gpa, .{ .id = w.cb.next_id, .title = "v2", .updated = w.cb.clock });
        w.cb.next_id += 1;
    }
    const r = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    const all = try cat.list(w.arena);
    try testing.expectEqual(@as(usize, 2), all.len);
    for (all) |m| try testing.expectEqualStrings("v2", m.name);
    try testing.expect(w.gh.milestoneBy("v2") != null);
    try testing.expect(w.gh.milestoneBy("v2 (2)") != null);
    try testing.expectEqual(@as(usize, 2), w.cb.ms.items.len);
    try w.quiet();
}

test "mirror: closed before its blocker, it waits on Forgejo, refused; the rest goes" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(234);
    const step = try w.repo.create(w.arena, .{ .title = "Step" }, .{});
    const epic = try w.repo.create(w.arena, .{
        .title = "Epic",
        .blocked_by = &.{step.id},
    }, .{});
    _ = try w.run(.{});
    try w.quiet();
    const on_cb = try w.copy(&w.cb, epic.id);
    try testing.expectEqual(@as(usize, 1), on_cb.blockers.items.len);
    // Closed and renamed here while its blocker is open: Forgejo answers 412.
    _ = try w.repo.edit(w.arena, epic.id, .{ .title = "Epic, done" }, .{});
    _ = try w.repo.setState(w.arena, epic.id, .{ .state = .closed, .reason = "completed" }, .{});
    for (0..2) |_| {
        const r = try w.run(.{});
        var refused: usize = 0;
        for (r.pushed) |p| for (p.failures) |f| {
            try testing.expect(f.refused);
            refused += 1;
        };
        try testing.expectEqual(@as(usize, 1), refused);
        try testing.expectEqual(ic.State.open, on_cb.state);
        try testing.expectEqualStrings("Epic, done", on_cb.title);
        try testing.expectEqual(ic.State.closed, (try w.copy(&w.gh, epic.id)).state);
    }
    // Held, it costs no write: Forgejo would refuse it.
    const cw = w.cb.writes;
    _ = try w.run(.{});
    try testing.expectEqual(cw, w.cb.writes);
    // The blocker closed: so is it there.
    _ = try w.repo.setState(w.arena, step.id, .{ .state = .closed, .reason = "completed" }, .{});
    const r = try w.run(.{});
    for (r.pushed) |p| try testing.expectEqual(@as(usize, 0), p.failures.len);
    try testing.expectEqual(ic.State.closed, on_cb.state);
}

test "mirror: GitHub's label names ignore case: its `bug` is our `Bug`, nothing loops" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(235);
    // GitHub has `bug` on an issue of its own.
    const n = try w.gh.openBy("ada", "Theirs", "");
    w.gh.get(n).?.labels = &.{"bug"};
    const mine = try w.repo.create(w.arena, .{ .title = "Ours", .labels = &.{"Bug"} }, .{});
    _ = try w.run(.{});
    try w.quiet();
    const copy = try w.copy(&w.gh, mine.id);
    try testing.expectEqualStrings("bug", copy.labels[0]);
    try testing.expectEqualStrings("Bug", (try w.repo.find(w.arena, mine.id)).?.labels[0]);
    try testing.expectEqualStrings("Bug", (try w.copy(&w.cb, mine.id)).labels[0]);
    // Spelled otherwise there: no change here.
    copy.labels = &.{"BUG"};
    copy.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqualStrings("Bug", (try w.repo.find(w.arena, mine.id)).?.labels[0]);
    try w.quiet();
    // Taken off on GitHub: off here.
    copy.labels = &.{};
    copy.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), (try w.repo.find(w.arena, mine.id)).?.labels.len);
    try w.quiet();
    // Two spellings here are one label there; taken off there, both go.
    _ = try w.repo.edit(w.arena, mine.id, .{ .add_labels = &.{ "Bug", "bug" } }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 1), copy.labels.len);
    try w.quiet();
    copy.labels = &.{};
    copy.updated += 5;
    _ = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), (try w.repo.find(w.arena, mine.id)).?.labels.len);
    try testing.expectEqual(@as(usize, 0), copy.labels.len);
    try w.quiet();
}

test "mirror: text over GitHub's limits is cut there, with a note; the whole stays here" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(236);
    const long = try w.arena.alloc(u8, 70_000);
    @memset(long, 'x');
    const longer = try w.arena.alloc(u8, 270_000);
    @memset(longer, 'y');
    const made = try w.repo.create(w.arena, .{ .title = "Logs", .body = long }, .{});
    _ = try w.repo.comment(w.arena, made.id, .{ .text = longer }, .{});
    const r = try w.run(.{});
    for (r.pushed) |p| try testing.expectEqual(@as(usize, 0), p.failures.len);
    const on_gh = try w.copy(&w.gh, made.id);
    try testing.expect(on_gh.body.len <= 65_536);
    try testing.expect(std.mem.find(u8, on_gh.body, exporter.cut_note) != null);
    try testing.expect(on_gh.comments.items[0].body.len <= 262_144);
    try testing.expect((try w.copy(&w.cb, made.id)).body.len > 70_000);
    try w.quiet();
    // Edited on GitHub, the cut copy doesn't cut the text here: it goes back.
    on_gh.body = try std.mem.concat(w.arena, u8, &.{ "Edited. ", on_gh.body });
    on_gh.updated += 5;
    _ = try w.run(.{});
    const here = (try w.repo.find(w.arena, made.id)).?;
    try testing.expectEqual(@as(usize, 70_000), here.description.len);
    try testing.expect(!std.mem.startsWith(u8, on_gh.body, "Edited. "));
    try w.quiet();
    // The note taken out there too: still the cut copy, not taken in.
    const note_at = std.mem.find(u8, on_gh.body, exporter.cut_note).?;
    on_gh.body = try w.arena.dupe(u8, on_gh.body[0..note_at]);
    on_gh.updated += 5;
    _ = try w.run(.{});
    const still = (try w.repo.find(w.arena, made.id)).?;
    try testing.expectEqual(@as(usize, 70_000), still.description.len);
    try testing.expect(std.mem.find(u8, on_gh.body, exporter.cut_note) != null);
    // A cut comment edited on GitHub: not taken in either.
    const c = &on_gh.comments.items[0];
    c.body = try w.arena.dupe(u8, c.body[0..1000]);
    c.updated += 5;
    on_gh.updated += 5;
    _ = try w.run(.{});
    const comments = (try w.repo.find(w.arena, made.id)).?.comments;
    try testing.expectEqual(@as(usize, 270_000), (try comments[0].currentText(w.arena)).len);
    try w.quiet();
    // Words like the note's in a text on Codeberg are its own: taken in.
    const on_cb = try w.copy(&w.cb, made.id);
    const quote = try std.fmt.allocPrint(w.arena, "{s} said \"{s}\"", .{
        on_cb.body, exporter.cut_note,
    });
    on_cb.body = quote;
    on_cb.updated += 5;
    _ = try w.run(.{});
    const quoted = (try w.repo.find(w.arena, made.id)).?.description;
    try testing.expect(std.mem.find(u8, quoted, exporter.cut_note) != null);
}

test "mirror: a copy cut for GitHub stays known after the mirror state is lost" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(242);
    const long = try w.arena.alloc(u8, 70_000);
    @memset(long, 'x');
    const longer = try w.arena.alloc(u8, 270_000);
    @memset(longer, 'y');
    const made = try w.repo.create(w.arena, .{ .title = "Logs", .body = long }, .{});
    _ = try w.repo.comment(w.arena, made.id, .{ .text = longer }, .{});
    _ = try w.run(.{});
    try w.quiet();
    // Lost (or saved by 0.9.1, which drops the flags): paired again.
    try w.dropStates();
    _ = try w.run(.{});
    try w.quiet();
    const on_gh = try w.copy(&w.gh, made.id);
    on_gh.body = try std.mem.concat(w.arena, u8, &.{ on_gh.body[0..1000], "\nEdited." });
    const c = &on_gh.comments.items[0];
    c.body = try w.arena.dupe(u8, c.body[0..1000]);
    c.updated += 5;
    on_gh.updated += 5;
    _ = try w.run(.{ .full = true });
    const here = (try w.repo.find(w.arena, made.id)).?;
    try testing.expectEqual(@as(usize, 70_000), here.description.len);
    try testing.expectEqual(@as(usize, 270_000), (try here.comments[0].currentText(w.arena)).len);
}

test "mirror: a dry run lists what goes from forge to forge, reactions, images, transfers" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(237);
    const a = try w.gh.openBy("ada", "Epic", "");
    const b = try w.gh.openBy("ada", "Blocked", "");
    _ = try w.run(.{});
    try w.quiet();
    // On GitHub: b blocked by a, and bob's heart on a.
    try w.gh.get(b).?.blockers.append(w.gh.gpa, a);
    w.gh.get(b).?.updated += 5;
    try w.gh.reactBy(a, null, "bob", "heart");
    w.gh.get(a).?.updated += 5;
    const gw = w.gh.writes;
    const cw = w.cb.writes;
    const dry = try w.dryRun(.{});
    try testing.expectEqual(gw, w.gh.writes);
    try testing.expectEqual(cw, w.cb.writes);
    // The blocker goes to Codeberg, the heart as the bot's there.
    try testing.expectEqual(@as(usize, 1), dry.links.len);
    try testing.expectEqualStrings("codeberg", dry.links[0].target);
    var hearts: usize = 0;
    for (dry.planned) |p| hearts += @intFromBool(std.mem.find(u8, p.what, "heart") != null);
    // The hub has no heart yet in a dry run: the bot's waits for the run.
    try testing.expectEqual(@as(usize, 0), hearts);
    const real = try w.run(.{});
    try testing.expectEqual(dry.links.len, real.links.len);
    try w.quiet();

    // A reaction here goes as the bot's: listed, not sent.
    var hub: HubIssue = undefined;
    for (try w.repo.loadAll(w.arena)) |h| if (World.numberOn(&w.gh, h) == b) {
        hub = h;
    };
    _ = try w.repo.react(w.arena, hub.id, .{ .emoji = "rocket" }, .{});
    const dry2 = try w.dryRun(.{});
    var rockets: usize = 0;
    for (dry2.planned) |p| {
        rockets += @intFromBool(std.mem.find(u8, p.what, "react rocket") != null);
    }
    try testing.expectEqual(@as(usize, 2), rockets);

    // Transferred away from Codeberg: the preview makes a new copy there.
    w.cb.get((try w.copy(&w.cb, hub.id)).number).?.moved_to = "acme/elsewhere";
    const dry3 = try w.dryRun(.{ .full = true });
    var created: usize = 0;
    for (dry3.pushed) |p| if (std.mem.eql(u8, p.target, "codeberg")) {
        created = p.count(.created);
    };
    try testing.expectEqual(@as(usize, 1), created);
}

test "mirror: a due date cleared here: Forgejo keeps its own, and it doesn't come back" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(238);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    const ms = try cat.create(w.arena, .{
        .name = "v1.0",
        .due = fields_fmt.Date.parse("2026-12-01"),
    }, .{});
    // A dry run lists the milestone for both forges, and makes none.
    const dry = try w.dryRun(.{});
    var creates: usize = 0;
    for (dry.planned) |p| creates += @intFromBool(std.mem.eql(u8, p.what, "create milestone v1.0"));
    try testing.expectEqual(@as(usize, 2), creates);
    try testing.expectEqual(@as(usize, 0), w.gh.ms.items.len + w.cb.ms.items.len);
    _ = try w.run(.{});
    try w.quiet();
    _ = try cat.edit(w.arena, ms.id, .{ .due = .clear }, .{});
    _ = try w.run(.{});
    try testing.expect(w.gh.milestoneBy("v1.0").?.due == null);
    // Forgejo's API can't clear it: there it stays, here it's gone.
    try testing.expectEqualStrings("2026-12-01", w.cb.milestoneBy("v1.0").?.due.?);
    try testing.expect((try cat.find(w.arena, ms.id)).?.due == null);
    try w.quiet();
    try testing.expect((try cat.find(w.arena, ms.id)).?.due == null);
    // A date set on Codeberg is a change: here and on GitHub.
    try w.cb.editMilestone(w.arena, w.cb.milestoneBy("v1.0").?.id, .{ .due = "2027-02-01" });
    _ = try w.run(.{});
    const due = (try cat.find(w.arena, ms.id)).?.due.?;
    try testing.expectEqualStrings("2027-02-01", try std.fmt.allocPrint(w.arena, "{f}", .{due}));
    try testing.expectEqualStrings("2027-02-01", w.gh.milestoneBy("v1.0").?.due.?);
    try w.quiet();
}

test "mirror: deleted here with an open dependency, closed on Forgejo; what it blocked closes" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(239);
    w.cb.delete_forbidden = true;
    const step = try w.repo.create(w.arena, .{ .title = "Step" }, .{});
    const doomed = try w.repo.create(w.arena, .{
        .title = "Doomed",
        .blocked_by = &.{step.id},
    }, .{});
    const after = try w.repo.create(w.arena, .{
        .title = "After",
        .blocked_by = &.{doomed.id},
    }, .{});
    _ = try w.run(.{});
    try w.quiet();
    const on_cb = try w.copy(&w.cb, doomed.id);
    _ = try w.repo.setDeleted(w.arena, doomed.id, .{}, .{});
    _ = try w.run(.{});
    // Its own dependency off there, as it is gone here: closed, with the note.
    try testing.expectEqual(ic.State.closed, on_cb.state);
    try testing.expectEqual(@as(usize, 0), on_cb.blockers.items.len);
    try testing.expect(std.mem.find(u8, on_cb.body, "_Deleted._") != null);
    // What it blocked closes there.
    _ = try w.repo.setState(w.arena, after.id, .{ .state = .closed, .reason = "completed" }, .{});
    const r = try w.run(.{});
    for (r.pushed) |p| try testing.expectEqual(@as(usize, 0), p.failures.len);
    try testing.expectEqual(ic.State.closed, (try w.copy(&w.cb, after.id)).state);
    try w.quiet();
}

test "mirror: a dry run after a milestone's rename or delete there plans no write back" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(241);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    _ = try cat.create(w.arena, .{ .name = "v1" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    try w.gh.editMilestone(w.arena, w.gh.milestoneBy("v1").?.id, .{ .title = "v1.1" });
    const renamed = try w.dryRun(.{});
    for (renamed.planned) |p| {
        const back = std.mem.eql(u8, p.target, "github") and std.mem.startsWith(u8, p.what, "edit");
        try testing.expect(!back);
    }
    _ = try w.run(.{});
    try w.quiet();
    // Deleted on Codeberg: the run retires it, and creates nothing there.
    const on_cb = w.cb.milestoneBy("v1.1").?;
    for (w.cb.ms.items, 0..) |m, k| if (m.id == on_cb.id) {
        _ = w.cb.ms.orderedRemove(k);
        break;
    };
    const deleted = try w.dryRun(.{ .full = true });
    var retires: usize = 0;
    for (deleted.planned) |p| {
        try testing.expect(!std.mem.startsWith(u8, p.what, "create"));
        retires += @intFromBool(std.mem.find(u8, p.what, "retired here") != null);
    }
    try testing.expectEqual(@as(usize, 1), retires);
}

test "mirror: a link to an issue gone there fails alone; a token's 403 isn't a refusal" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(243);
    const a = try w.gh.openBy("ada", "A", "");
    const b = try w.gh.openBy("ada", "B", "");
    const c = try w.gh.openBy("ada", "C", "");
    _ = try w.run(.{});
    try w.quiet();
    var ids: [3][]const u8 = undefined;
    for (try w.repo.loadAll(w.arena)) |h| {
        const num = World.numberOn(&w.gh, h).?;
        ids[if (num == a) 0 else if (num == b) 1 else 2] = h.id;
    }
    // c deleted on GitHub, unseen by a listing of changes; both get a blocker here.
    w.gh.get(c).?.deleted = true;
    _ = try w.repo.edit(w.arena, ids[2], .{ .add_blocked_by = &.{ids[0]} }, .{});
    _ = try w.repo.edit(w.arena, ids[1], .{ .add_blocked_by = &.{ids[0]} }, .{});
    const r = try w.run(.{});
    try testing.expectEqualSlices(u64, &.{a}, w.gh.get(b).?.blockers.items);
    for (r.failures) |f| try testing.expect(!f.refused);
    // The next run lists everything: c's delete comes in, nothing fails.
    const next = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), next.failures.len);
    try testing.expect((try w.repo.find(w.arena, ids[2])).?.deleted);

    // A token that can't write issues there: its 403 on a reaction is no refusal.
    w.gh.forbidden_all = "Resource not accessible by personal access token";
    _ = try w.repo.react(w.arena, ids[1], .{ .emoji = "rocket" }, .{});
    _ = try w.repo.edit(w.arena, ids[1], .{ .remove_blocked_by = &.{ids[0]} }, .{});
    const t = try w.run(.{});
    var token: usize = 0;
    for (t.failures) |f| if (f.err == error.Forbidden) {
        try testing.expect(!f.refused);
        token += 1;
    };
    try testing.expect(token > 0);
}

test "mirror: lost state: a `v2 (2)` closed there pairs again; a new `Sprint` isn't a retired one" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(245);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    _ = try cat.create(w.arena, .{ .name = "v2" }, .{});
    _ = try cat.create(w.arena, .{ .name = "v2", .allow_taken_name = true }, .{});
    const sprint = try cat.create(w.arena, .{ .name = "Sprint" }, .{});
    _ = try w.run(.{});
    try w.quiet();
    // v2 (2) closed there, then the states lost: paired again, none doubled.
    try w.gh.editMilestone(w.arena, w.gh.milestoneBy("v2 (2)").?.id, .{ .state = .closed });
    try w.dropStates();
    _ = try w.run(.{});
    try w.quiet();
    try testing.expectEqual(@as(usize, 3), (try cat.list(w.arena)).len);
    try testing.expectEqual(@as(usize, 3), w.gh.ms.items.len);
    // Sprint deleted on GitHub (retired here), then a new open one there.
    for (w.gh.ms.items, 0..) |m, n| if (std.mem.eql(u8, m.title, "Sprint")) {
        _ = w.gh.ms.orderedRemove(n);
        break;
    };
    _ = try w.run(.{ .full = true });
    const Status = fields_fmt.MilestoneStatus;
    try testing.expectEqual(Status.retired, (try cat.find(w.arena, sprint.id)).?.status);
    _ = try w.gh.createMilestone(w.arena, .{ .title = "Sprint", .description = "" });
    // A dry run plans no close of it either.
    const dry = try w.dryRun(.{ .full = true });
    for (dry.planned) |p| try testing.expect(!std.mem.eql(u8, p.what, "edit milestone Sprint"));
    _ = try w.run(.{ .full = true });
    try testing.expectEqual(ic.State.open, w.gh.milestoneBy("Sprint").?.state);
}

test "mirror: a lone link to an issue gone there makes the next run list everything" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(246);
    const a = try w.gh.openBy("ada", "A", "");
    const c = try w.gh.openBy("ada", "C", "");
    _ = try w.run(.{});
    try w.quiet();
    var ids: [2][]const u8 = undefined;
    for (try w.repo.loadAll(w.arena)) |h| {
        ids[if (World.numberOn(&w.gh, h).? == a) 0 else 1] = h.id;
    }
    w.gh.get(c).?.deleted = true;
    _ = try w.repo.edit(w.arena, ids[1], .{ .add_blocked_by = &.{ids[0]} }, .{});
    _ = try w.run(.{});
    const next = try w.run(.{});
    try testing.expectEqual(@as(usize, 0), next.failures.len);
    try testing.expect((try w.repo.find(w.arena, ids[1])).?.deleted);
}

test "mirror: deleted here, its blocker closed here but held open on Forgejo: it closes there" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(247);
    w.cb.delete_forbidden = true;
    const first = try w.repo.create(w.arena, .{ .title = "First" }, .{});
    const then = try w.repo.create(w.arena, .{ .title = "Then", .blocked_by = &.{first.id} }, .{});
    const doomed = try w.repo.create(w.arena, .{
        .title = "Doomed",
        .blocked_by = &.{then.id},
    }, .{});
    _ = try w.run(.{});
    try w.quiet();
    // Then closed here: Forgejo holds it, First is open there.
    _ = try w.repo.setState(w.arena, then.id, .{ .state = .closed, .reason = "completed" }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(ic.State.open, (try w.copy(&w.cb, then.id)).state);
    const on_cb = try w.copy(&w.cb, doomed.id);
    _ = try w.repo.setDeleted(w.arena, doomed.id, .{}, .{});
    _ = try w.run(.{});
    try testing.expectEqual(ic.State.closed, on_cb.state);
    try testing.expectEqual(@as(usize, 0), on_cb.blockers.items.len);
}

test "mirror: milestones as objects; renames, due dates, retire" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(60);
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    const ms = try cat.create(w.arena, .{
        .name = "v1.0",
        .due = fields_fmt.Date.parse("2026-12-01"),
    }, .{});
    const made = try w.repo.create(w.arena, .{
        .title = "Ship it",
        .milestone = .{ .link = .{ .id = ms.id } },
    }, .{});
    _ = try w.run(.{});
    try testing.expectEqualStrings("2026-12-01", w.gh.milestoneBy("v1.0").?.due.?);
    try testing.expectEqualStrings("2026-12-01", w.cb.milestoneBy("v1.0").?.due.?);
    try testing.expectEqualStrings("v1.0", (try w.copy(&w.cb, made.id)).milestone.?);
    try w.quiet();

    // Renamed on GitHub: here and on Codeberg, its issues with it.
    try w.gh.editMilestone(w.arena, w.gh.milestoneBy("v1.0").?.id, .{ .title = "v1.1" });
    _ = try w.run(.{});
    try testing.expectEqualStrings("v1.1", (try cat.find(w.arena, ms.id)).?.name);
    try testing.expect(w.cb.milestoneBy("v1.0") == null);
    try testing.expectEqualStrings("v1.1", (try w.copy(&w.cb, made.id)).milestone.?);
    try testing.expectEqual(@as(usize, 1), w.gh.ms.items.len);
    try w.quiet();

    // A due date on Codeberg.
    try w.cb.editMilestone(w.arena, w.cb.milestoneBy("v1.1").?.id, .{ .due = "2027-01-15" });
    _ = try w.run(.{});
    try testing.expectEqualStrings("2027-01-15", w.gh.milestoneBy("v1.1").?.due.?);
    const due = (try cat.find(w.arena, ms.id)).?.due.?;
    try testing.expectEqualStrings("2027-01-15", try std.fmt.allocPrint(w.arena, "{f}", .{due}));
    try w.quiet();

    // One only Codeberg has comes here and goes to GitHub.
    _ = try w.cb.createMilestone(w.arena, .{ .title = "v2", .description = "Later" });
    _ = try w.run(.{});
    try testing.expectEqualStrings("Later", w.gh.milestoneBy("v2").?.description);
    try w.quiet();

    // Retired here: closed on both, nothing deleted.
    _ = try cat.edit(w.arena, ms.id, .{ .status = .retired }, .{});
    _ = try w.run(.{});
    try testing.expectEqual(ic.State.closed, w.gh.milestoneBy("v1.1").?.state);
    try testing.expectEqual(ic.State.closed, w.cb.milestoneBy("v1.1").?.state);
    try w.quiet();
    try testing.expectEqual(@as(usize, 2), (try cat.list(w.arena)).len);
}

test "mirror: an image named without an extension goes to Forgejo; one refused fails alone" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(231);
    w.gh.uploads = false;
    const samples = @import("../format/attachment.zig").samples;
    w.cb.max_upload = samples.png.len;
    const Att = attachments_mod.Attachments(GitSim);
    const att = Att.fromRepo(w.repo);
    const made = try w.repo.create(w.arena, .{ .title = "Looks off" }, .{});
    // As one that came in from GitHub (`/user-attachments/assets/<uuid>`).
    const pad: [64]u8 = @splat(0);
    const big = samples.png ++ pad;
    const added = try att.add(w.arena, made.id, .{ .files = &.{
        .{ .name = "big.png", .data = big },
        .{ .name = "0f9e8d7c-6b5a-4c3d-9e2f-1a0b9c8d7e6f", .data = samples.png },
    } }, .{});
    const link = try std.fmt.allocPrint(w.arena, "![b](attachment:{s}) ![s](attachment:{s})", .{
        added.ids[0], added.ids[1],
    });
    _ = try w.repo.edit(w.arena, made.id, .{ .description = link }, .{});
    for (0..2) |_| {
        const r = try w.run(.{});
        try testing.expectEqual(@as(usize, 1), r.failures.len);
        try testing.expect(r.failures[0].refused);
        try testing.expectEqual(@as(u32, 1), w.cb.uploaded);
    }
    // A dry run lists an upload, and makes none.
    const more = try att.add(w.arena, made.id, .{
        .files = &.{.{ .name = "more.png", .data = samples.png }},
    }, .{});
    const with = try std.fmt.allocPrint(w.arena, "{s} ![m](attachment:{s})", .{
        link, more.ids[0],
    });
    _ = try w.repo.edit(w.arena, made.id, .{ .description = with }, .{});
    const dry = try w.dryRun(.{});
    var uploads: usize = 0;
    for (dry.planned) |p| uploads += @intFromBool(std.mem.startsWith(u8, p.what, "upload more"));
    try testing.expectEqual(@as(usize, 1), uploads);
    try testing.expectEqual(@as(u32, 1), w.cb.uploaded);
}

test "mirror: images uploaded to Forgejo, downloaded from forges, notes on GitHub" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(61);
    w.gh.uploads = false;
    w.repo.limits.max_attachment_bytes = 1000;
    const samples = @import("../format/attachment.zig").samples;
    const Att = attachments_mod.Attachments(GitSim);
    const att = Att.fromRepo(w.repo);
    const made = try w.repo.create(w.arena, .{ .title = "Looks off" }, .{});
    const added = try att.add(w.arena, made.id, .{
        .files = &.{.{ .name = "shot.png", .data = samples.png }},
    }, .{});
    const link = try std.fmt.allocPrint(w.arena, "See ![shot](attachment:{s})", .{added.ids[0]});
    _ = try w.repo.edit(w.arena, made.id, .{ .description = link }, .{});
    _ = try w.run(.{});
    const on_cb = try w.copy(&w.cb, made.id);
    try testing.expectEqual(@as(u32, 1), w.cb.uploaded);
    try testing.expect(std.mem.find(u8, on_cb.body, "https://codeberg.org/attachments/") != null);
    const on_gh = try w.copy(&w.gh, made.id);
    try testing.expect(std.mem.find(u8, on_gh.body, "_(image not mirrored: shot)_") != null);
    try w.quiet();
    try testing.expectEqual(@as(u32, 1), w.cb.uploaded);

    // An image in a comment on Codeberg: an attachment here, linked.
    const url = try w.cb.host(samples.jpeg);
    const said = try std.fmt.allocPrint(w.arena, "Mine: ![x]({s})", .{url});
    _ = try w.cb.commentBy(on_cb.number, "carol", said);
    // And one too large to take.
    const filler: [2000]u8 = @splat('x');
    const big_url = try w.cb.host("\xff\xd8" ++ filler);
    const big = try std.fmt.allocPrint(w.arena, "Big: ![b]({s})", .{big_url});
    _ = try w.cb.commentBy(on_cb.number, "carol", big);
    _ = try w.run(.{});
    const hub = (try w.repo.find(w.arena, made.id)).?;
    try testing.expectEqual(@as(usize, 2), hub.attachments.len);
    var said_here: []const u8 = "";
    var big_here: []const u8 = "";
    for (hub.comments) |c| {
        const x = try c.currentText(w.arena);
        if (std.mem.startsWith(u8, x, "Mine:")) said_here = x;
        if (std.mem.startsWith(u8, x, "Big:")) big_here = x;
    }
    const want = try std.fmt.allocPrint(w.arena, "attachment:{s}", .{hub.attachments[1].id});
    try testing.expect(std.mem.find(u8, said_here, want) != null);
    try testing.expect(std.mem.find(u8, big_here, big_url) != null);
    // On GitHub the comment says what's missing; Codeberg keeps its own.
    try testing.expectEqual(@as(u32, 1), w.cb.uploaded);
    var noted = false;
    for (on_gh.comments.items) |c| {
        noted = noted or std.mem.find(u8, c.body, "image not mirrored: x") != null;
    }
    try testing.expect(noted);
    _ = try w.run(.{});
    const downloads = w.cb.downloaded;
    try w.quiet();
    try testing.expectEqual(downloads, w.cb.downloaded);
}

test "mirror: an edit on GitHub keeps the image its note stands for" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(63);
    w.gh.uploads = false;
    const samples = @import("../format/attachment.zig").samples;
    const att = attachments_mod.Attachments(GitSim).fromRepo(w.repo);
    const made = try w.repo.create(w.arena, .{ .title = "Looks off" }, .{});
    const added = try att.add(w.arena, made.id, .{
        .files = &.{.{ .name = "shot.png", .data = samples.png }},
    }, .{});
    const link = try std.fmt.allocPrint(w.arena, "See ![shot](attachment:{s})", .{added.ids[0]});
    _ = try w.repo.edit(w.arena, made.id, .{ .description = link }, .{});
    _ = try w.run(.{});
    const on_gh = try w.copy(&w.gh, made.id);
    const note = std.mem.find(u8, on_gh.body, "_(image not mirrored: shot)_").?;
    // bob adds a line on GitHub, the note as it is.
    const edited = try w.gh.by(on_gh.number, "bob", .body);
    const was = std.mem.trimEnd(u8, on_gh.body, "\n");
    edited.body = try std.fmt.allocPrint(w.arena, "{s}\n\nAlso on 2.0.", .{was});
    _ = try w.run(.{});
    const want = try std.fmt.allocPrint(w.arena, "{s}\n\nAlso on 2.0.", .{link});
    try testing.expectEqualStrings(want, (try w.repo.find(w.arena, made.id)).?.description);
    const on_cb = try w.copy(&w.cb, made.id);
    try testing.expect(std.mem.find(u8, on_cb.body, "image not mirrored") == null);
    try testing.expect(std.mem.find(u8, on_gh.body[note..], "image not mirrored: shot") != null);
    try w.quiet();
}

test "mirror: on GitHub an image links the repository's LFS when it is the git remote" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(62);
    w.gh.uploads = false;
    w.remote = "origin";
    try w.repo.backend.configAdd("remote.origin.url", "git@github.com:acme/app.git");
    const samples = @import("../format/attachment.zig").samples;
    const att = attachments_mod.Attachments(GitSim).fromRepo(w.repo);
    const made = try w.repo.create(w.arena, .{ .title = "Looks off" }, .{});
    const added = try att.add(w.arena, made.id, .{
        .files = &.{.{ .name = "shot.png", .data = samples.png }},
    }, .{});
    const link = try std.fmt.allocPrint(w.arena, "![shot](attachment:{s})", .{added.ids[0]});
    _ = try w.repo.edit(w.arena, made.id, .{ .description = link }, .{});
    _ = try w.run(.{});
    const on_gh = try w.copy(&w.gh, made.id);
    const want = try std.fmt.allocPrint(w.arena, "https://github.com/acme/app/raw/", .{});
    try testing.expect(std.mem.find(u8, on_gh.body, want) != null);
    const file = try std.fmt.allocPrint(w.arena, "/{s}.png)", .{added.ids[0]});
    try testing.expect(std.mem.find(u8, on_gh.body, file) != null);
    try w.quiet();
}

/// `issue` sent to forge `f` as its author (`Sender`, `Mode.author`), as a
/// clone does before its push: linked here, and no mirror has seen it there.
fn sendAs(w: *World, f: *FakeForge, login: []const u8) !void {
    const sender = @import("Sender.zig");
    const bot = f.account;
    f.account = .{ .login = login, .id = 7, .name = login };
    defer f.account = bot;
    var s = sender.Sender(GitSim, FakeForge).init(w.repo, f);
    const r = try s.run(w.arena, .{ .remote = "origin", .mode = .author });
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    _ = try sender.link(GitSim, w.repo, w.arena, "origin", f.repo);
}

test "mirror: closed there before the mirror saw an issue sent as you: the close comes in" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(260);
    // A run before it: the state is there, without the issue.
    _ = try w.repo.create(w.arena, .{ .title = "Older" }, .{});
    _ = try w.run(.{});
    const a = try w.repo.create(w.arena, .{
        .title = "Crash",
        .body = "It crashes.",
        .labels = &.{"bug"},
    }, .{});
    try sendAs(&w, &w.gh, "ada");
    const g = try w.copy(&w.gh, a.id);
    // A pull request merged there closes it.
    _ = try w.gh.by(g.number, "bob", .state);
    g.state = .closed;
    g.state_reason = .completed;
    g.closed = g.updated;

    const dry = try w.dryRun(.{});
    try testing.expectEqual(@as(u32, 1), dry.pulled[0].applied);
    const r = try w.run(.{});
    try testing.expectEqual(@as(u32, 1), r.pulled[0].applied);
    const h = (try w.repo.find(w.arena, a.id)).?;
    try testing.expect(w.repo.isDone(h));
    try testing.expectEqualStrings("completed", h.field("Reason").?);
    try testing.expectEqual(ic.State.closed, g.state);
    try testing.expectEqual(ic.State.closed, (try w.copy(&w.cb, a.id)).state);
    // What only the hub had goes there.
    try testing.expectEqualStrings("bug", g.labels[0]);
    try w.quiet();
}

test "mirror: an issue not seen there yet: each field changed there comes in, the rest goes" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(261);
    w.gh.says_editors = true;
    const a = try w.repo.create(w.arena, .{
        .title = "Crash",
        .body = "It crashes.",
        .labels = &.{"bug"},
        .priority = .high,
    }, .{});
    const c = try w.repo.comment(w.arena, a.id, .{ .text = "Since 0.9." }, .{});
    const kept = try w.repo.comment(w.arena, a.id, .{ .text = "On Linux." }, .{});
    try sendAs(&w, &w.gh, "ada");
    const g = try w.copy(&w.gh, a.id);
    _ = try w.gh.by(g.number, "bob", .title);
    g.title = "Crash on start";
    _ = try w.gh.by(g.number, "bob", .labels);
    g.labels = &.{"triaged"};
    _ = try w.gh.by(g.number, "bob", .assignees);
    g.assignees = &.{"bob"};
    _ = try w.gh.createMilestone(w.arena, .{ .title = "v1", .description = "" });
    _ = try w.gh.by(g.number, "bob", .milestone);
    g.milestone = "v1";
    g.locked = true;
    g.body = try std.mem.replaceOwned(u8, w.arena, g.body, "crashes.", "crashes at once.");
    g.editor = "bob";
    const gc = &g.comments.items[0];
    gc.body = try std.mem.replaceOwned(u8, w.arena, gc.body, "0.9.", "0.9.1.");
    gc.editor = "bob";
    g.updated = w.gh.tick();
    gc.updated = g.updated;

    _ = try w.run(.{});
    const h = (try w.repo.find(w.arena, a.id)).?;
    try testing.expectEqualStrings("Crash on start", h.title);
    try testing.expectEqualStrings("It crashes at once.", h.description);
    try testing.expectEqual(@as(usize, 2), h.labels.len);
    try testing.expectEqual(@as(usize, 1), h.assignees.len);
    try testing.expectEqualStrings("v1", h.milestone.?);
    try testing.expect(h.locked);
    // Never set there: not a change there.
    try testing.expectEqual(@as(?core_fmt.Priority, .high), h.priority);
    for (h.comments) |x| {
        const want = if (x.oid.eql(c.tip)) "Since 0.9.1." else "On Linux.";
        if (x.oid.eql(c.tip) or x.oid.eql(kept.tip))
            try testing.expectEqualStrings(want, try x.currentText(w.arena));
    }
    try testing.expectEqualStrings("Crash on start", g.title);
    try testing.expectEqual(@as(usize, 3), g.labels.len);
    try testing.expectEqualStrings("Crash on start", (try w.copy(&w.cb, a.id)).title);
    try w.quiet();
}

test "mirror: an issue not seen there yet: a later change here wins; an old copy isn't an edit" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(262);
    const later: Signature = .{
        .name = "Ada",
        .email = "ada@example.org",
        .time = 1_900_000_000,
        .tz_offset_minutes = 0,
    };
    const a = try w.repo.create(w.arena, .{ .title = "Crash", .body = "It crashes." }, .{});
    const b = try w.repo.create(w.arena, .{ .title = "Other", .body = "First." }, .{});
    const said = try w.repo.comment(w.arena, b.id, .{ .text = "Said." }, .{});
    try sendAs(&w, &w.gh, "ada");
    const ga = try w.copy(&w.gh, a.id);
    const gb = try w.copy(&w.gh, b.id);
    // Both sides retitle a; here later (the run is after both).
    _ = try w.gh.by(ga.number, "bob", .title);
    ga.title = "Theirs";
    w.fx.world.clock.now = 1_900_000_100;
    _ = try w.repo.edit(w.arena, a.id, .{ .title = "Ours", .author = later }, .{});
    // b's texts change here; there only a comment moves its time on.
    _ = try w.repo.edit(w.arena, b.id, .{ .description = "Second." }, .{});
    _ = try w.repo.commentEvent(w.arena, b.id, .{
        .target = said.tip,
        .event = .edit,
        .text = "Said better.",
    }, .{});
    w.gh.clock = 1_950_000_000;
    _ = try w.gh.commentBy(gb.number, "bob", "Me too");
    gb.comments.items[0].updated = gb.updated;

    _ = try w.run(.{});
    try testing.expectEqualStrings("Ours", (try w.repo.find(w.arena, a.id)).?.title);
    try testing.expectEqualStrings("Ours", ga.title);
    try testing.expectEqualStrings("Second.", (try w.repo.find(w.arena, b.id)).?.description);
    try testing.expectEqualStrings("Second.", text.strip(gb.body).text);
    try testing.expectEqualStrings("Said better.", text.strip(gb.comments.items[0].body).text);
    try w.quiet();
}

test "mirror: a lost state: what changed there since still comes in, copies aren't edits" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(263);
    const a = try w.repo.create(w.arena, .{ .title = "One", .body = "See #" ++ "2." }, .{});
    const b = try w.repo.create(w.arena, .{ .title = "Two", .body = "@ada: see it." }, .{});
    _ = try w.repo.comment(w.arena, b.id, .{ .text = "Also #" ++ "1." }, .{});
    _ = try w.run(.{});
    try w.quiet();
    const before_a = (try w.repo.find(w.arena, a.id)).?.tip;
    const before_b = (try w.repo.find(w.arena, b.id)).?.tip;
    try w.dropStates();
    _ = try w.run(.{});
    // Nothing changed there: no commit here.
    try testing.expect(before_a.eql((try w.repo.find(w.arena, a.id)).?.tip));
    try testing.expect(before_b.eql((try w.repo.find(w.arena, b.id)).?.tip));
    try w.quiet();
    // Closed on one, and a copy's text edited where the forge says by whom.
    try w.dropStates();
    w.gh.says_editors = true;
    const c = try w.copy(&w.cb, a.id);
    _ = try w.cb.by(c.number, "bob", .state);
    c.state = .closed;
    c.closed = c.updated;
    const g = try w.copy(&w.gh, b.id);
    g.body = try std.mem.replaceOwned(u8, w.arena, g.body, "see it.", "see it now.");
    g.editor = "bob";
    g.updated = w.gh.tick();
    _ = try w.run(.{});
    const edited = (try w.repo.find(w.arena, b.id)).?;
    try testing.expectEqualStrings("@ada: see it now.", edited.description);
    try testing.expect(w.repo.isDone((try w.repo.find(w.arena, a.id)).?));
    try testing.expectEqual(ic.State.closed, (try w.copy(&w.gh, a.id)).state);
    try w.quiet();
}

test "mirror: edits credited to their editor where the forge says, else noted" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(63);
    w.gh.says_editors = true;
    const n = try w.gh.openBy("ada", "Crash", "It crashes.");
    _ = try w.run(.{});
    const id = (try w.repo.loadAll(w.arena))[0].id;
    // bob edits ada's body on GitHub; no timeline event says so.
    const g = w.gh.get(n).?;
    g.body = "It crashes on start.";
    g.editor = "bob";
    g.updated += 5;
    _ = try w.run(.{});
    var h = (try w.repo.find(w.arena, id)).?;
    var rev = h.description_history[h.description_history.len - 1];
    try testing.expectEqualStrings("It crashes on start.", rev.text);
    try testing.expectEqualStrings("bob", rev.author.name);

    // On Codeberg nobody says who: the author, noted.
    const c = try w.copy(&w.cb, id);
    c.body = try std.mem.replaceOwned(u8, w.arena, c.body, "on start.", "on start. Only on Linux.");
    c.updated += 5;
    _ = try w.run(.{});
    h = (try w.repo.find(w.arena, id)).?;
    rev = h.description_history[h.description_history.len - 1];
    try testing.expectEqualStrings("It crashes on start. Only on Linux.", rev.text);
    const obj = (try w.repo.backend.readObject(w.arena, rev.oid)).?;
    try testing.expect(std.mem.find(u8, obj.data, "(edited on Codeberg)") != null);
    try testing.expect(std.mem.find(u8, obj.data, "X-Original-Author: ") != null);
}

test "mirror: a first run imports a forge's issues and writes nothing back there" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(91);
    // Forgejo alone, the default: its #n are the hub's.
    w.cb.repo = .{ .forge = .forgejo, .host = "git.example.com", .owner = "acme", .name = "app" };
    w.targets[0] = .{ .name = "forgejo", .forge = &w.cb, .is_default = true };
    // Ada's profile has her email: the hub knows her by it.
    w.cb.emails = &.{.{ "ada", "ada@example.org" }};
    const pr = try w.cb.addPull("A pull request");
    const n = try w.cb.openBy("ada", "Crash", "Fixed by #" ++ "1.  \r\nSee it.\r\n");
    try testing.expectEqual(@as(u64, 1), pr);
    _ = try w.cb.createMilestone(w.arena, .{ .title = "v1", .description = "" });
    const i = w.cb.get(n).?;
    i.milestone = "v1";
    i.assignees = &.{"ada"};
    _ = try w.cb.commentBy(n, "bob", "PR #" ++ "1 does it.  \r\nOk.");
    const before = w.cb.writes;
    var m = Mirror(GitSim, FakeForge).init(w.repo, w.targets[0..1]);
    const r = try m.run(w.arena, .{});
    try testing.expectEqual(@as(u32, 1), r.pulled[0].imported);
    // Nothing went back: the forge's text is its authors'.
    try testing.expectEqual(before, w.cb.writes);
    const hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expect(std.mem.find(u8, hub.description, "#1") != null);
    try testing.expect(std.mem.find(u8, hub.description, "/issues/") == null);
    // The milestone is the catalog's.
    try testing.expect(hub.milestone_id != null);
    try testing.expectEqual(@as(usize, 1), hub.assignees.len);
    try testing.expectEqualStrings("ada@example.org", hub.assignees[0].email);
    // Later runs still know her login there.
    var again = Mirror(GitSim, FakeForge).init(w.repo, w.targets[0..1]);
    _ = try again.run(w.arena, .{ .full = true });
    try testing.expectEqual(before, w.cb.writes);
    try testing.expectEqualStrings("ada", w.cb.get(n).?.assignees[0]);
}

test "mirror: a forge's milestone change moves the catalog link" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(92);
    _ = try w.gh.createMilestone(w.arena, .{ .title = "v1", .description = "" });
    _ = try w.gh.createMilestone(w.arena, .{ .title = "v2", .description = "" });
    const n = try w.gh.openBy("ada", "Crash", "");
    w.gh.get(n).?.milestone = "v1";
    _ = try w.run(.{});
    const cat = milestone_mod.Catalog(GitSim).fromRepo(w.repo);
    const v1 = (try cat.resolve(w.arena, "v1")).one;
    const v2 = (try cat.resolve(w.arena, "v2")).one;
    var hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqualStrings(v1.id, hub.milestone_id.?);
    try w.quiet();
    // Moved to v2 on GitHub: linked to v2 here, and on Codeberg.
    const g = try w.gh.by(n, "bob", .milestone);
    g.milestone = "v2";
    _ = try w.run(.{});
    hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqualStrings(v2.id, hub.milestone_id.?);
    try testing.expectEqualStrings("v2", hub.milestone.?);
    try testing.expectEqualStrings("v2", g.milestone.?);
    try testing.expectEqualStrings("v2", (try w.copy(&w.cb, hub.id)).milestone.?);
    try w.quiet();
    // Taken off on Codeberg: none here, and none on GitHub.
    const c = try w.cb.by((try w.copy(&w.cb, hub.id)).number, "carol", .milestone);
    c.milestone = null;
    _ = try w.run(.{});
    hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expect(hub.milestone_id == null);
    try testing.expect(hub.milestone == null);
    try testing.expect(w.gh.get(n).?.milestone == null);
    try w.quiet();
}

test "mirror: an issue whose milestone is a name only is linked once the catalog has it" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(93);
    // As upstream or an older import wrote it: text, no catalog yet.
    const made = try w.repo.create(w.arena, .{
        .title = "Crash",
        .milestone = .named("v1"),
    }, .{});
    const r1 = try w.run(.{});
    try testing.expectEqualStrings("v1", (try w.copy(&w.gh, made.id)).milestone.?);
    // The forges' milestone came into the catalog: linked to it.
    const r2 = try w.run(.{});
    try testing.expectEqual(@as(u32, 1), r1.milestones_linked + r2.milestones_linked);
    const hub = (try w.repo.find(w.arena, made.id)).?;
    try testing.expect(hub.milestone_id != null);
    try testing.expectEqualStrings("v1", hub.milestone.?);
    try w.quiet();
}

test "mirror: references keep their source without a default" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(223);
    w.targets[0].is_default = false;
    _ = try w.gh.addPull("pull one");
    _ = try w.gh.addPull("pull two");
    const first = try w.gh.openBy("ada", "First", "First body.");
    const second = try w.gh.openBy("bob", "Second", "Original.");
    _ = try w.run(.{});
    try w.quiet();
    const g = try w.gh.by(second, "bob", .body);
    g.body = "See #3 for details.";
    _ = try w.gh.commentBy(second, "bob", "Same as #3");
    _ = try w.run(.{});
    const hub = try w.repo.loadAll(w.arena);
    const h1 = for (hub) |h| {
        if (World.numberOn(&w.gh, h) == first) break h;
    } else return error.Missing;
    const h2 = for (hub) |h| {
        if (World.numberOn(&w.gh, h) == second) break h;
    } else return error.Missing;
    const cb1 = try w.copy(&w.cb, h1.id);
    const cb2 = try w.copy(&w.cb, h2.id);
    try testing.expectEqual(@as(u64, 1), cb1.number);
    try testing.expectEqualStrings(
        "See https://github.com/acme/app/issues/3 for details.",
        text.strip(cb2.body).text,
    );
    try testing.expectEqualStrings(
        "Same as https://github.com/acme/app/issues/3",
        text.strip(cb2.comments.items[cb2.comments.items.len - 1].body).text,
    );
    try w.quiet();
    // The other direction preserves Codeberg's identity as well.
    _ = try w.cb.commentBy(cb2.number, "carol", "See #1");
    _ = try w.run(.{});
    const gh2 = w.gh.get(second).?;
    try testing.expectEqualStrings(
        "See https://codeberg.org/acme/app/issues/1",
        text.strip(gh2.comments.items[gh2.comments.items.len - 1].body).text,
    );
    try w.quiet();
}

test "mirror: a selected mirror uses the configured default's numbers" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(225);
    _ = try w.gh.addPull("pull one");
    _ = try w.gh.addPull("pull two");
    _ = try w.gh.openBy("ada", "First", "First body.");
    const second = try w.gh.openBy("bob", "Second", "Original.");
    _ = try w.run(.{});
    try w.quiet();
    const h = for (try w.repo.loadAll(w.arena)) |h| {
        if (World.numberOn(&w.gh, h) == second) break h;
    } else return error.Missing;
    const cb = try w.copy(&w.cb, h.id);
    const cfg = try repo_config.parse(w.arena,
        \\[mirrors]
        \\    default = github
        \\[mirror "github"]
        \\    url = github:acme/app
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
    );
    // Only Codeberg is selected; GitHub still defines the hub's #n.
    var m = Mirror(GitSim, FakeForge).init(w.repo, w.targets[1..]);
    m.config = &cfg;
    _ = try w.repo.edit(w.arena, h.id, .{ .description = "See #3 here." }, .{});
    _ = try m.run(w.arena, .{});
    try testing.expectEqualStrings("See #1 here.", text.strip(cb.body).text);
    const g = try w.cb.by(cb.number, "bob", .body);
    g.body = "Same as #1.";
    _ = try m.run(w.arena, .{});
    const changed = (try w.repo.find(w.arena, h.id)).?;
    try testing.expectEqualStrings("Same as #3.", changed.description);
    try testing.expectEqualStrings("Same as #1.", text.strip(cb.body).text);
}

test "mirror: a commit close without default numbering is not undone" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(226);
    w.targets[0].is_default = false;
    _ = try w.gh.addPull("a pull request");
    const n = try w.gh.openBy("ada", "First", "");
    _ = try w.run(.{});
    try w.quiet();
    const h = for (try w.repo.loadAll(w.arena)) |h| {
        if (World.numberOn(&w.gh, h) == n) break h;
    } else return error.Missing;
    const cb = try w.copy(&w.cb, h.id);
    try testing.expectEqual(@as(u64, 1), cb.number);
    w.cb.commits = &.{.{ "abc123", "Fixes #1" }};
    const e = try w.cb.by(cb.number, "ada", .state);
    e.state = .closed;
    e.closed = e.updated;
    e.events.items[e.events.items.len - 1].commit = "abc123";
    const r = try w.run(.{});
    try testing.expectEqual(@as(u32, 0), r.pulled[1].wrong_closes);
    try testing.expectEqual(ic.State.closed, cb.state);
    try testing.expectEqualStrings("closed", (try w.repo.find(w.arena, h.id)).?.state.text());
}

test "mirror: a CRLF comment on a linked issue isn't written back" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(94);
    const n = try w.gh.openBy("ada", "Crash", "x");
    _ = try w.run(.{});
    try w.quiet();
    _ = try w.gh.commentBy(n, "bob", "line one\r\nline two\r\n");
    const before = w.gh.writes;
    _ = try w.run(.{});
    try testing.expectEqual(before, w.gh.writes);
    try testing.expectEqualStrings(
        "line one\r\nline two\r\n",
        w.gh.get(n).?.comments.items[0].body,
    );
    try w.quiet();
}

test "mirror: #n on a forge that isn't the default stays its author's there" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(98);
    // A first run: Codeberg's issues name each other and a pull request.
    const pr = try w.cb.addPull("pr");
    const a = try w.cb.openBy("bob", "A", "See #3.");
    const b = try w.cb.openBy("bob", "B", "See #2. Fixed by #1.");
    try testing.expectEqual(@as(u64, 1), pr);
    const before = w.cb.writes;
    _ = try w.run(.{});
    try testing.expectEqual(before, w.cb.writes);
    try testing.expectEqualStrings("See #3.", text.strip(w.cb.get(a).?.body).text);
    try testing.expectEqualStrings("See #2. Fixed by #1.", text.strip(w.cb.get(b).?.body).text);
    try w.quiet();
    // Later: a new issue there naming its pull request.
    const c = try w.cb.openBy("bob", "C", "Fixed by #1.");
    _ = try w.run(.{});
    try testing.expectEqualStrings("Fixed by #1.", text.strip(w.cb.get(c).?.body).text);
    try w.quiet();
}

test "mirror: after an import, a first run keeps its profile-email assignees" {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(95);
    w.gh.emails = &.{.{ "ada", "ada@example.org" }};
    const n = try w.gh.openBy("ada", "Crash", "x");
    w.gh.get(n).?.assignees = &.{"ada"};
    var im = importer.Importer(GitSim, FakeForge).init(w.repo, &w.gh);
    const p = try im.plan(w.arena, .{ .state = .all });
    _ = try im.apply(w.arena, p, null, .{ .state = .all });
    const hub = (try w.repo.loadAll(w.arena))[0];
    try testing.expectEqualStrings("ada@example.org", hub.assignees[0].email);
    // The import's user cache, as `git issue mirror` reads it.
    const Cache = struct {
        fn loginOf(_: ?*anyopaque, email: []const u8) ?[]const u8 {
            return if (std.mem.eql(u8, email, "ada@example.org")) "ada" else null;
        }
    };
    w.targets[0].logins = .{ .call = Cache.loginOf };
    const before = w.gh.writes;
    var m = Mirror(GitSim, FakeForge).init(w.repo, w.targets[0..1]);
    _ = try m.run(w.arena, .{});
    try testing.expectEqual(before, w.gh.writes);
    try testing.expectEqualStrings("ada", w.gh.get(n).?.assignees[0]);
    // Noted in the state: later runs know her without the cache.
    w.targets[0].logins = null;
    var again = Mirror(GitSim, FakeForge).init(w.repo, w.targets[0..1]);
    _ = try again.run(w.arena, .{ .full = true });
    try testing.expectEqual(before, w.gh.writes);
    try testing.expectEqualStrings("ada", w.gh.get(n).?.assignees[0]);
}

test "mirror: a person a profile names on one forge goes by their login on the other" {
    for ([_]bool{ false, true }) |mapped| {
        var w: World = .{};
        defer w.fx.deinit();
        try w.setUp(if (mapped) 97 else 96);
        // Ada's GitHub profile has her email: the hub knows her by it.
        w.gh.emails = &.{.{ "ada", "ada@example.org" }};
        if (mapped) {
            w.cb.collaborators = &.{ "ada-l", "mirror-bot" };
            w.config = try repo_config.parse(w.arena,
                \\[person "ada"]
                \\    github = ada
                \\    codeberg = ada-l
            );
        }
        const login = if (mapped) "ada-l" else "ada";
        const n = try w.gh.openBy("ada", "Crash", "");
        w.gh.get(n).?.assignees = &.{"ada"};
        _ = try w.run(.{});
        var hub = (try w.repo.loadAll(w.arena))[0];
        try testing.expectEqualStrings("ada@example.org", hub.assignees[0].email);
        // On Codeberg by her login there: [person]'s, else the same.
        const on_cb = try w.copy(&w.cb, hub.id);
        try testing.expectEqual(@as(usize, 1), on_cb.assignees.len);
        try testing.expectEqualStrings(login, on_cb.assignees[0]);
        try w.quiet();
        // Unassigned on Codeberg: gone here and on GitHub.
        on_cb.assignees = &.{};
        on_cb.updated += 5;
        _ = try w.run(.{});
        hub = (try w.repo.loadAll(w.arena))[0];
        try testing.expectEqual(@as(usize, 0), hub.assignees.len);
        try testing.expectEqual(@as(usize, 0), w.gh.get(n).?.assignees.len);
        try w.quiet();
    }
}
