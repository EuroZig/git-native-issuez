//! Sending your own writes through a forge, as you, for a clone that
//! can't push to the hub (8e04680). The hub's mirror brings them in: an
//! issue keeps its UUID (the marker names it), a comment says which
//! commit it was here (`X-Sent-Commit`), and sync then takes the hub's
//! copy in place of the local one.
//!
//! What goes: what the local view has and the hub's (the remote's issues
//! as sync fetched them last) doesn't, limited to what the forge lets
//! someone without write access do:
//!
//! - an issue you opened that the hub doesn't have: created, with a
//!   marker naming its UUID above the description;
//! - on your own issues: title, description, close and reopen;
//! - your comments: posted with a marker naming their commit, edited,
//!   deleted;
//! - your reactions, on any issue or comment the forge has.
//!
//! Labels, assignees, milestones, dates and others' text stay local.
//! What was sent is recorded (`sent.zig`) after each issue, so nothing
//! goes twice while the hub hasn't mirrored it; a create whose record a
//! stopped run didn't write is found by its marker instead of sent again.
//!
//! A clone that can push sends too (740d6ca, `Mode.author`, `asMe`):
//! its own new issues and comments, and edits of what it
//! posted there, go out as you before the push, `link` records them here
//! as the mirror records its own posts, and the push hands the hub those
//! links: its mirror then takes the posts as the copies there instead of
//! posting its own. Everything else stays with the mirror.
//!
//! git config `issue.<remote>.send` (`configured`): true, this clone
//! can't push and sends in place of the push; false, it never sends;
//! unset, as you before the push (`asMe`), and asked once when a push is
//! refused.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ic = @import("../import/contract.zig");
const repo_mod = @import("../engine/repo.zig");
const sync_mod = @import("../engine/sync.zig");
const issue_model = @import("../model/issue.zig");
const object = @import("../backend/object.zig");
const exporter = @import("Exporter.zig");
const text = @import("text.zig");
const sent_mod = @import("sent.zig");
const mirror_mod = @import("Mirror.zig");

const contract = @import("../backend/contract.zig");
const repo_config = @import("../engine/repo_config.zig");
const import_cli = @import("../import/cli.zig");
const token_mod = @import("../auth/token.zig");

const Oid = object.Oid;
const Issue = issue_model.Issue;
const Comment = issue_model.Comment;
const Record = sent_mod.Record;
const fingerprint = sent_mod.fingerprint;
const IdMap = std.StringHashMapUnmanaged(u64);
const StateOf = struct { ic.State, ?ic.StateReason, []const u8 };

pub const Mode = enum {
    /// Can't push: in place of the push, the hub's mirror brings it in.
    outsider,
    /// Pushes too: only new issues and comments of yours and edits of what
    /// you posted there go, before the push; `link` then records them.
    author,
};

pub const Options = struct {
    mode: Mode = .outsider,
    /// The remote's key (its name, or `sync.remoteKey` of a URL): what it
    /// has is what sync fetched last, `refs/issuez-sync/<remote>/seen/`.
    remote: []const u8,
    /// Emails that are you besides git's identity (the hub's name for you,
    /// from the mirror's `[person]`). The forge's noreply address of the
    /// account is always you.
    emails: []const []const u8 = &.{},
    dry_run: bool = false,
    /// Forge writes in one run; the next run goes on.
    max_writes: u32 = 200,
    /// Only these issues, by full ID; null: every one.
    only: ?[]const []const u8 = null,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const What = enum {
    issue,
    title,
    description,
    state,
    comment,
    comment_edit,
    comment_delete,
    react,
    unreact,
};

pub const Sent = struct {
    id: []const u8,
    title: []const u8,
    number: u64,
    what: What,
    /// The comment's commit, for comments and their reactions.
    comment: ?Oid = null,
    emoji: ?[]const u8 = null,
    /// Found on the forge by its marker after a run that stopped before
    /// recording it: recorded now, not sent again.
    repaired: bool = false,
};

pub const Held = struct {
    id: []const u8,
    title: []const u8,
    why: Why,
    /// The comments waiting.
    comments: u32,

    pub const Why = enum {
        /// Locked there: only people with write access comment.
        locked,
        /// The hub has the issue, but not on this forge yet: its mirror
        /// hasn't run since it was opened.
        not_on_forge,
    };
};

pub const Failure = struct { id: []const u8, number: ?u64, err: anyerror, problem: []const u8 };

pub const Result = struct {
    repository: ic.Repository,
    /// Who it wrote as.
    account: ic.User,
    sent: []const Sent,
    held: []const Held,
    failures: []const Failure,
    writes: u32,
    /// Why it stopped early: the write budget (`error.WriteBudget`), a
    /// rate limit, the network, Canceled; the next run goes on.
    stopped: ?anyerror = null,
    problem: []const u8 = "",

    /// What went, not counting repairs.
    pub fn posted(r: Result) u32 {
        var n: u32 = 0;
        for (r.sent) |s| n += @intFromBool(!s.repaired);
        return n;
    }

    pub fn count(r: Result, what: What) usize {
        var n: usize = 0;
        for (r.sent) |s| n += @intFromBool(s.what == what and !s.repaired);
        return n;
    }
};

/// git config `issue.<remote>.send`: true sends through the forge in
/// place of a push, false never sends; null when unset (`asMe` before the
/// push, and `git issue sync` asks once a push is refused).
pub fn configured(comptime B: type, backend: *B, arena: Allocator, remote: []const u8) ?bool {
    const key = std.fmt.allocPrint(arena, "issue.{s}.send", .{remote}) catch return null;
    const v = (backend.configGet(arena, key) catch null) orelse return null;
    return configBool(v);
}

fn configBool(v: []const u8) ?bool {
    for ([_][]const u8{ "true", "yes", "on", "1" }) |t|
        if (std.ascii.eqlIgnoreCase(v, t)) return true;
    for ([_][]const u8{ "false", "no", "off", "0" }) |f|
        if (std.ascii.eqlIgnoreCase(v, f)) return false;
    return null;
}

/// Where a clone sends its own new issues and comments as you before the
/// push (`Mode.author`), or null for nowhere.
pub const AsMe = struct {
    repository: ic.Repository,

    /// Whether it may use a token from `source`: one you saved
    /// (`git issue auth login`, git's credentials, upstream's file), not
    /// the environment's or `--token`, which in CI are a bot's.
    pub fn takes(source: token_mod.Source) bool {
        return switch (source) {
            .env, .flag, .gh, .gt => false,
            .store, .git_credential, .upstream_file => true,
        };
    }
};

/// Where to send as you before the push, with `issue.<remote>.send` unset:
/// where `.gitissuez` names a mirror to send to (`pickTarget`) that this
/// clone trusts, which posts everything there anyway, so only who posts it
/// changes; not
/// in CI (`ci`). Set, nowhere: true sends in place of the push instead.
pub fn asMe(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: []const u8,
    config: ?*const repo_config.RepoConfig,
    ci: bool,
) ?AsMe {
    if (configured(B, backend, arena, remote) != null) return null;
    if (ci) return null;
    // Only to a mirror you trusted here (`pickTarget`): the mirror posts
    // everything there anyway, so only who posts it changes.
    const cfg = config orelse return null;
    if (cfg.mirrors.len == 0) return null;
    return .{ .repository = targetOf(B, backend, arena, remote, cfg) orelse return null };
}

/// Remembers the answer to "send through the forge?" in git config
/// `issue.<remote>.send`, in place of what was there; null unsets it.
pub fn remember(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: []const u8,
    yes: ?bool,
) (B.Error || Allocator.Error)!void {
    const key = try std.fmt.allocPrint(arena, "issue.{s}.send", .{remote});
    const old = backend.configGetAll(arena, key) catch &.{};
    for (old) |v| backend.configUnsetValue(key, v) catch {};
    const y = yes orelse return;
    try backend.configAdd(key, if (y) "true" else "false");
}

/// Records here what was sent to the forge `r` (`Mode.author`), as the
/// mirror records its own posts: the issue's `Provider-ID` and each
/// comment's `Provider-Comment-ID`, where the issue doesn't have them
/// yet. The push then tells the hub's mirror they are there. Returns how
/// many it wrote.
pub fn link(
    comptime B: type,
    repo: repo_mod.Repo(B),
    arena: Allocator,
    remote: []const u8,
    r: ic.Repository,
) repo_mod.Repo(B).Error!u32 {
    const store: sent_mod.Store(B) = .{ .backend = repo.backend, .remote = remote };
    var n: u32 = 0;
    for (try store.ids(arena)) |id| {
        const loaded = try store.load(arena, id);
        const rec = loaded.record;
        const number = rec.number orelse continue;
        // Sent to another forge before: its links are its mirror's.
        const provider = rec.provider orelse continue;
        if (r.numberOf(provider) != number) continue;
        var issue = (try repo.find(arena, id)) orelse continue;
        var linked = false;
        for (issue.provider_ids) |pid| if (r.numberOf(pid) != null) {
            linked = true;
        };
        if (!linked) {
            try exporter.recordIssueLink(repo, arena, id, r, number);
            n += 1;
            issue = (try repo.find(arena, id)) orelse continue;
        }
        for (rec.comments.items) |c| {
            if (c.body == null) continue;
            const done = for (issue.comments) |ic_| {
                const cid = ic_.provider_comment_id orelse continue;
                if (exporter.commentNumber(r, cid) == c.id) break true;
            } else false;
            if (done) continue;
            const oid = for (issue.comments) |x| {
                const hex = x.oid.hex();
                if (std.mem.eql(u8, hex.slice(), c.oid)) break x.oid;
            } else continue;
            try exporter.recordCommentLink(repo, arena, id, r, number, oid, c.id);
            n += 1;
        }
    }
    return n;
}

/// After a push (`Mode.author`): the records of issues whose links the
/// remote has now are dropped. The hub has what was sent, and says where.
pub fn forget(
    comptime B: type,
    repo: repo_mod.Repo(B),
    arena: Allocator,
    remote: []const u8,
) repo_mod.Repo(B).Error!void {
    const store: sent_mod.Store(B) = .{ .backend = repo.backend, .remote = remote };
    for (try store.ids(arena)) |id| {
        var loaded = try store.load(arena, id);
        const local = (try repo.find(arena, id)) orelse continue;
        // What the push handed over, or a fetch found there since.
        const there = for ([_]sync_mod.Record{ .pushed, .seen }) |kind| {
            const name = try sync_mod.recordRef(arena, remote, kind, .issues, id);
            const tip = (try repo.backend.resolveRef(name)) orelse continue;
            if (tip.eql(local.tip)) break true;
        } else false;
        if (!there) continue;
        loaded.record = .{};
        store.save(arena, id, &loaded) catch |e| switch (e) {
            error.RefConflict => {},
            else => |x| return x,
        };
    }
}

/// Where sending goes, or why nowhere (`pickTarget`).
pub const Pick = union(enum) {
    forge: ic.Repository,
    /// The mirror it would be, which this clone doesn't trust.
    untrusted: []const u8,
    /// The mirror it would be, whose `url` names no repository on a forge.
    bad_url: struct { name: []const u8, url: []const u8 },
    /// Several mirrors, no `[mirrors] default`, and none is the remote's.
    no_default,
    /// No mirror, and the remote isn't on a forge it knows.
    unknown,

    pub fn repository(p: Pick) ?ic.Repository {
        return switch (p) {
            .forge => |r| r,
            else => null,
        };
    }
};

/// Where sending goes:
/// - no mirror in `.gitissuez` (`config`): the forge the remote's URL names;
/// - one: that one;
/// - several: `[mirrors] default`, else the one on the remote's forge.
/// A mirror must be trusted here: `.gitissuez` is anyone's commit, so an
/// untrusted one is `untrusted`, not the remote's forge, and the hub's
/// mirror brings back only what reaches a mirror.
pub fn pickTarget(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: []const u8,
    config: ?*const repo_config.RepoConfig,
) Pick {
    const own = remoteRepository(B, backend, arena, remote);
    const cfg = config orelse return if (own) |r| .{ .forge = r } else .unknown;
    if (cfg.mirrors.len == 0) return if (own) |r| .{ .forge = r } else .unknown;
    const m = cfg.defaultMirror() orelse for (cfg.mirrors) |m| {
        const r = m.repository() catch continue;
        if (own) |o| if (r.eql(o)) break m;
    } else return .no_default;
    const r = m.repository() catch return .{ .bad_url = .{ .name = m.name, .url = m.url } };
    if (!(repo_config.trusted(B, arena, backend, m) catch false)) return .{ .untrusted = m.name };
    return .{ .forge = r };
}

/// Why `p` sends nowhere, for a message: "can't tell which forge to send
/// to: <this>".
pub fn whyNoTarget(arena: Allocator, p: Pick) Allocator.Error![]const u8 {
    return switch (p) {
        .forge => "",
        .untrusted => |name| std.fmt.allocPrint(
            arena,
            "the forge {s} isn't trusted in this clone (git issue mirror trust {s})",
            .{ name, name },
        ),
        .bad_url => |m| std.fmt.allocPrint(
            arena,
            "the mirror {s}'s url '{s}' in `.gitissuez` names no repository on a forge: " ++
                "write it as github:owner/repo or forgejo:host/owner/repo, or let " ++
                "`git issue mirror add <web URL>` write it",
            .{ m.name, m.url },
        ),
        .no_default => "`.gitissuez` names several forges, none of them the remote's, " ++
            "and no [mirrors] default",
        .unknown => "the remote isn't on GitHub, Codeberg or another Forgejo or Gitea, " ++
            "and `.gitissuez` names no forge",
    };
}

/// `pickTarget`'s forge, null when there is none.
pub fn targetOf(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: []const u8,
    config: ?*const repo_config.RepoConfig,
) ?ic.Repository {
    return pickTarget(B, backend, arena, remote, config).repository();
}

/// The repository the remote's URL names on a forge it knows.
fn remoteRepository(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    remote: []const u8,
) ?ic.Repository {
    const url = if (contract.isRemoteUrl(remote))
        remote
    else
        (import_cli.remoteUrl(arena, backend, remote) catch null) orelse return null;
    const parsed = (import_cli.parseRemoteUrl(arena, url) catch null) orelse return null;
    return parsed.repository(parsed.forge orelse return null);
}

/// The key sync keeps a remote's refs under: its name, or `url-<hash>`.
pub fn remoteKeyOf(arena: Allocator, remote: []const u8) Allocator.Error![]const u8 {
    if (contract.isRemoteUrl(remote)) return sync_mod.remoteKey(arena, remote);
    return remote;
}

pub const Waiting = struct {
    id: []const u8,
    /// The hub doesn't have the issue at all yet.
    new: bool,
    /// Comments sent and not in the hub's copy yet: their commits here.
    comments: []const Oid,

    pub fn hasComment(w: Waiting, oid: Oid) bool {
        for (w.comments) |c| if (c.eql(oid)) return true;
        return false;
    }
};

/// What was sent through the forge and isn't back in the hub's copy yet
/// (the remote's issues as sync fetched them last), by issue: what `ls`,
/// `show` and the TUI mark as waiting. `remote` is the remote's key
/// (`remoteKeyOf`).
pub fn waiting(
    comptime B: type,
    repo: repo_mod.Repo(B),
    arena: Allocator,
    remote: []const u8,
) repo_mod.Repo(B).Error![]const Waiting {
    const store: sent_mod.Store(B) = .{ .backend = repo.backend, .remote = remote };
    var out: std.ArrayList(Waiting) = .empty;
    for (try store.ids(arena)) |id| {
        const local = (try repo.find(arena, id)) orelse continue;
        const name = try sync_mod.recordRef(arena, remote, .seen, .issues, id);
        const hub_tip = try repo.backend.resolveRef(name);
        if (hub_tip) |t| if (t.eql(local.tip)) continue;
        const hub: ?Issue = if (hub_tip) |t|
            try repo.load(arena, .{ .name = name, .tip = t })
        else
            null;
        const loaded = try store.load(arena, id);
        var comments: std.ArrayList(Oid) = .empty;
        for (loaded.record.comments.items) |c| {
            if (c.body == null) continue;
            if (hubComment(hub, c.oid) != null) continue;
            for (local.comments) |lc| {
                const hex = lc.oid.hex();
                if (std.mem.eql(u8, hex.slice(), c.oid)) try comments.append(arena, lc.oid);
            }
        }
        try out.append(arena, .{ .id = id, .new = hub == null, .comments = comments.items });
    }
    return out.items;
}

/// The issues a run to `remote` can skip: no record waiting, and here as
/// the remote has them (as sync fetched them last, or pushed them). The
/// hub has all of those, and its mirror posts them; a run that would skip
/// every issue needn't ask the forge who you are.
pub fn settled(
    comptime B: type,
    repo: repo_mod.Repo(B),
    arena: Allocator,
    remote: []const u8,
) repo_mod.Repo(B).Error!std.StringHashMapUnmanaged(void) {
    const store: sent_mod.Store(B) = .{ .backend = repo.backend, .remote = remote };
    var waiting_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (try store.ids(arena)) |id| try waiting_ids.put(arena, id, {});
    // Each tip the remote had, by issue: here as one of them, the hub has it.
    var there: std.StringHashMapUnmanaged(void) = .empty;
    for ([_]sync_mod.Record{ .seen, .pushed }) |kind| {
        const prefix = try sync_mod.recordRef(arena, remote, kind, .issues, "");
        for (try repo.backend.listRefs(arena, prefix)) |e| {
            const hex = e.oid.hex();
            const id = e.name[prefix.len..];
            const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ id, hex.slice() });
            try there.put(arena, key, {});
        }
    }
    var out: std.StringHashMapUnmanaged(void) = .empty;
    const here = "refs/issues/";
    for (try repo.backend.listRefs(arena, here)) |e| {
        const id = e.name[here.len..];
        if (waiting_ids.contains(id)) continue;
        const hex = e.oid.hex();
        const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ id, hex.slice() });
        if (there.contains(key)) try out.put(arena, id, {});
    }
    return out;
}

/// Whether a run to `remote` has anything to look at (`settled`).
pub fn anyUnsettled(
    comptime B: type,
    repo: repo_mod.Repo(B),
    arena: Allocator,
    remote: []const u8,
) repo_mod.Repo(B).Error!bool {
    const quiet = try settled(B, repo, arena, remote);
    const here = try repo.backend.listRefs(arena, "refs/issues/");
    return quiet.count() < here.len;
}

pub const Outgoing = struct { issues: u32 = 0, comments: u32 = 0 };

/// What a run to the forge `r` would send, counted here without asking
/// the forge, for a dry run: your issues neither the hub (the remote's
/// issues as sync fetched them last) nor `r` has, and your comments on
/// those and on issues `r` has, that neither the hub's copy nor a record
/// has. `emails` are you besides git's identity. A run may send less
/// (it knows the forge's account) and edits besides.
pub fn outgoing(
    comptime B: type,
    repo: repo_mod.Repo(B),
    arena: Allocator,
    remote: []const u8,
    r: ic.Repository,
    mode: Mode,
    emails: []const []const u8,
) repo_mod.Repo(B).Error!Outgoing {
    const store: sent_mod.Store(B) = .{ .backend = repo.backend, .remote = remote };
    const ident = try repo.backend.identity(arena);
    const me: Me = .{ .email = ident.author.email, .emails = emails };
    var out: Outgoing = .{};
    const quiet = try settled(B, repo, arena, remote);
    for (try repo.loadAll(arena)) |issue| {
        if (issue.has_local_only or quiet.contains(issue.id)) continue;
        const name = try sync_mod.recordRef(arena, remote, .seen, .issues, issue.id);
        const hub_tip = try repo.backend.resolveRef(name);
        const hub: ?Issue = if (hub_tip) |t|
            try repo.load(arena, .{ .name = name, .tip = t })
        else
            null;
        const rec = (try store.load(arena, issue.id)).record;
        const linked = rec.number != null or rec.pending_repository != null or
            linkedTo(r, issue) or (hub != null and linkedTo(r, hub.?));
        if (!linked) {
            // On the hub, not on the forge: its mirror posts it first.
            if (hub != null or !me.is(issue.author.email)) continue;
            out.issues += 1;
        }
        if (issue.locked and mode == .outsider) continue;
        for (issue.comments) |c| {
            if (!isText(c) or c.deleted or c.purged or !me.is(c.author.email)) continue;
            if (c.provider_comment_id != null) continue;
            const hex = c.oid.hex();
            if (rec.comment(hex.slice()) != null) continue;
            if (hubComment(hub, hex.slice()) != null) continue;
            if (exportedHere(issue, hex.slice())) continue;
            out.comments += 1;
        }
    }
    return out;
}

const Me = struct {
    email: []const u8,
    emails: []const []const u8,

    fn is(me: Me, email: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(email, me.email)) return true;
        for (me.emails) |e| if (std.ascii.eqlIgnoreCase(email, e)) return true;
        return false;
    }
};

const linkedTo = exporter.linkedTo;

/// A record here says the comment is on a forge already.
fn exportedHere(issue: Issue, oid: []const u8) bool {
    for (issue.comments) |c| if (c.exported_commit) |t| if (std.mem.eql(u8, t, oid)) return true;
    return false;
}

/// The hub's copy of a comment: the same commit, or the one it
/// imported from what was sent.
fn hubComment(hub: ?Issue, oid: []const u8) ?Comment {
    const h = hub orelse return null;
    for (h.comments) |c| {
        const hex = c.oid.hex();
        if (std.mem.eql(u8, hex.slice(), oid)) return c;
        if (c.sent_commit) |s| if (std.mem.eql(u8, s, oid)) return c;
    }
    return null;
}

/// The local rules check of a clone that sends through a forge
/// (`configured`): what the forge wouldn't take from you fails at once,
/// instead of staying here unseen. `Repo.policy`; the front ends drop it
/// for a write the user wants here only (`--local`).
///
/// Allowed: new issues with a title and a description; on your own
/// issues the title, description, close (with a reason) and reopen;
/// comments on any issue that isn't locked; edits and deletes of your
/// own comments; reactions.
pub fn Policy(comptime B: type) type {
    return struct {
        const Self = @This();
        const R = repo_mod.Repo(B);

        /// The emails that are you.
        emails: []const []const u8,
        /// The last refusal, for a front end's message.
        last: ?R.Refusal = null,

        pub fn policy(self: *Self) R.Policy {
            return .{ .context = self, .check = check };
        }

        fn isMe(self: *const Self, email: []const u8) bool {
            for (self.emails) |e| if (std.ascii.eqlIgnoreCase(e, email)) return true;
            return false;
        }

        fn no(key: []const u8, why: []const u8) R.Refusal {
            return .{ .key = key, .why = why };
        }

        fn check(
            context: *anyopaque,
            arena: Allocator,
            current: ?*const Issue,
            what: R.PolicyWrite,
        ) ?R.Refusal {
            const self: *Self = @ptrCast(@alignCast(context));
            self.last = self.judge(arena, current, what);
            return self.last;
        }

        fn judge(
            self: *const Self,
            arena: Allocator,
            current: ?*const Issue,
            what: R.PolicyWrite,
        ) ?R.Refusal {
            _ = arena;
            const field = "the forge takes only a title and a description from you";
            switch (what) {
                .create => |c| {
                    if (c.patch != null) return no("X-Kind", no_patches);
                    if (c.labels.len > 0) return no("Labels", field);
                    if (c.assignees.len > 0) return no("Assignee", field);
                    if (c.priority != null) return no("Priority", field);
                    if (c.milestone != null) return no("Milestone", field);
                    if (c.parent != null) return no("X-Parent", field);
                    if (c.blocked_by.len > 0) return no("X-Blocked-By", field);
                    if (c.start_date != null) return no("X-Start-Date", field);
                    if (c.due_date != null) return no("X-Due-Date", field);
                    if (c.estimate_minutes != null) return no("X-Estimate", field);
                    if (c.workflow != null) return no("X-Workflow-State", field);
                    if (c.locked) return no("X-Locked", field);
                    if (c.ref != null or c.refs.len > 0) return no("X-Ref", field);
                    if (c.extra.len > 0) return no(c.extra[0].key, field);
                    if (c.attachments.len > 0) return no("X-Attachment", no_attachments);
                    if (c.state != .open) return no("State", "a new issue starts open there");
                    return null;
                },
                .update => |u| {
                    const issue = current orelse return null;
                    if (issue.kind == .patch) return no("X-Kind", no_patches);
                    if (u.deleted != null)
                        return no("Issue", "only the forge's maintainers delete issues there");
                    if (u.reaction != null) return null;
                    const e = u.edit;
                    if (u.comment_event) |ce| {
                        for (issue.comments) |c| if (c.oid.eql(ce.target)) {
                            if (!self.isMe(c.author.email))
                                return no("Comment", "it's someone else's comment");
                            return null;
                        };
                        return null;
                    }
                    var rest = e;
                    rest.title = null;
                    rest.description = null;
                    rest.state = null;
                    rest.reason = null;
                    rest.comment = null;
                    rest.message = null;
                    rest.expect_edits = null;
                    if (!rest.isEmpty()) {
                        const theirs = "on the forge only its maintainers change that";
                        if (rest.attachments.isEmpty()) return no(firstField(rest), theirs);
                        return no("X-Attachment", no_attachments);
                    }
                    if (e.fixed_by != null) return no("Fixed-By", theirs_field);
                    if (e.release != null) return no("Release", theirs_field);
                    const fields_too = e.title != null or e.description != null or e.state != null;
                    if (fields_too and !self.isMe(issue.author.email))
                        return no("Issue", "it's someone else's issue: comment instead");
                    if (e.comment != null and issue.locked)
                        return no("Comment", "the issue is locked there");
                    return null;
                },
            }
        }
    };
}

const theirs_field = "the forge doesn't keep it";
const no_patches = "patches go through the repository, not a forge: they need push access";
const no_attachments = "the forge takes no attachments from here";

/// The first field an edit changes, by its trailer key.
fn firstField(e: repo_mod.EditSpec) []const u8 {
    if (e.set_labels != null or e.add_labels.len > 0 or e.remove_labels.len > 0) return "Labels";
    if (e.set_assignees != null or e.add_assignees.len > 0 or e.remove_assignees.len > 0)
        return "Assignee";
    if (e.priority != null) return "Priority";
    if (e.milestone != null) return "Milestone";
    if (e.parent != null) return "X-Parent";
    if (e.set_blocked_by != null or e.add_blocked_by.len > 0 or e.remove_blocked_by.len > 0)
        return "X-Blocked-By";
    if (e.start_date != null) return "X-Start-Date";
    if (e.due_date != null) return "X-Due-Date";
    if (e.estimate_minutes != null) return "X-Estimate";
    if (e.workflow != null) return "X-Workflow-State";
    if (e.rank != null) return "X-Rank";
    if (e.locked != null) return "X-Locked";
    if (e.ref != null or e.add_refs.len > 0 or e.remove_refs.len > 0) return "X-Ref";
    if (e.extra.len > 0) return e.extra[0].key;
    return "Issue";
}

pub fn Sender(comptime B: type, comptime F: type) type {
    ic.assertForge(F);
    return struct {
        const Self = @This();
        const Repo = repo_mod.Repo(B);
        const Store = sent_mod.Store(B);

        pub const Error = Repo.Error || ic.SourceError || Store.Error || error{WriteBudget};

        repo: Repo,
        forge: *F,

        pub fn init(repo: Repo, forge: *F) Self {
            return .{ .repo = repo, .forge = forge };
        }

        const Run = struct {
            self: *Self,
            arena: Allocator,
            options: Options,
            r: ic.Repository,
            account: ic.User,
            email: []const u8,
            store: Store,
            sent: std.ArrayList(Sent) = .empty,
            held: std.ArrayList(Held) = .empty,
            writes: u32 = 0,
            /// What the account made on the forge, by marker: read once,
            /// when an issue's create has no record.
            made: ?std.StringHashMapUnmanaged(ic.Issue) = null,

            fn write(ctx: *Run) Error!void {
                if (ctx.options.cancel) |c| if (c.load(.acquire)) return error.Canceled;
                if (ctx.writes >= ctx.options.max_writes) return error.WriteBudget;
                ctx.writes += 1;
            }

            fn isMe(ctx: *const Run, email: []const u8) bool {
                if (std.ascii.eqlIgnoreCase(email, ctx.email)) return true;
                for (ctx.options.emails) |e| if (std.ascii.eqlIgnoreCase(email, e)) return true;
                const login = exporter.noreplyLogin(ctx.r, email) orelse return false;
                return std.ascii.eqlIgnoreCase(login, ctx.account.login);
            }

            fn byMe(ctx: *const Run, user: ic.User) bool {
                return ctx.account.sameAccount(user);
            }

            const Extra = struct {
                comment: ?Oid = null,
                emoji: ?[]const u8 = null,
                repaired: bool = false,
            };

            fn note(ctx: *Run, issue: Issue, number: u64, what: What, x: Extra) Error!void {
                try ctx.sent.append(ctx.arena, .{
                    .id = issue.id,
                    .title = issue.title,
                    .number = number,
                    .what = what,
                    .comment = x.comment,
                    .emoji = x.emoji,
                    .repaired = x.repaired,
                });
            }

            /// The issue on the remote, as sync fetched it last.
            fn hubOf(ctx: *Run, id: []const u8) Error!?Issue {
                const remote = ctx.options.remote;
                const name = try sync_mod.recordRef(ctx.arena, remote, .seen, .issues, id);
                const tip = (try ctx.self.repo.backend.resolveRef(name)) orelse return null;
                return try ctx.self.repo.load(ctx.arena, .{ .name = name, .tip = tip });
            }

            fn numberOf(ctx: *const Run, issue: Issue) ?u64 {
                for (issue.provider_ids) |pid| if (ctx.r.numberOf(pid)) |n| return n;
                return null;
            }

            /// Issues the account opened with a marker, including their observed fields.
            fn madeByMarker(ctx: *Run, since: i64) Error!std.StringHashMapUnmanaged(ic.Issue) {
                if (ctx.made) |m| return m;
                var found: std.StringHashMapUnmanaged(ic.Issue) = .empty;
                const list = try ctx.self.forge.createdBy(ctx.arena, ctx.account.login, .{
                    .seconds = since - 600,
                });
                for (list) |m| {
                    if (!ctx.byMe(m.author)) continue;
                    const mk = text.strip(m.body).marker orelse continue;
                    if (mk == .issue) try found.put(ctx.arena, mk.issue, m);
                }
                ctx.made = found;
                return found;
            }

            fn sendIssue(ctx: *Run, issue: Issue) Error!void {
                // The materialized value can combine several commits. Until
                // it can be projected safely, don't send any of this issue.
                if (issue.has_local_only) return;
                const arena = ctx.arena;
                const hub = try ctx.hubOf(issue.id);
                var loaded = try ctx.store.load(arena, issue.id);
                const rec = &loaded.record;
                // A waiting merge keeps the local ref intact. Its fetched hub
                // copy can still tell us where to send the remaining work.
                const here = ctx.numberOf(issue);
                const there = if (hub) |h| ctx.numberOf(h) else null;
                if (here != null and there != null and here.? != there.?) return error.InvalidValue;
                const linked = here orelse there;
                if (!rec.isEmpty()) {
                    if (rec.pending_repository) |destination| {
                        const pending = ic.Repository.parseUrl(destination) catch
                            return error.InvalidValue;
                        if (!ctx.r.eql(pending)) return error.InvalidValue;
                    } else {
                        const provider = rec.provider orelse return error.InvalidValue;
                        const saved = ctx.r.numberOf(provider) orelse return error.InvalidValue;
                        if (rec.number != saved or (linked != null and linked.? != saved))
                            return error.InvalidValue;
                    }
                    const login = rec.account orelse return error.InvalidValue;
                    if (!ctx.byMe(.{ .login = login, .id = rec.account_id }))
                        return error.InvalidValue;
                }
                rec.account = ctx.account.login;
                rec.account_id = ctx.account.id;
                const mine = ctx.isMe(issue.author.email);
                var number = rec.number orelse linked;
                // Made by this run: no comments there to look through.
                var fresh = false;
                if (number == null) {
                    if (hub != null and rec.pending_repository == null) {
                        // Pushed already: the hub's mirror posts it.
                        if (ctx.options.mode == .author) return;
                        const pending = try ctx.myNewComments(issue, hub, rec);
                        if (pending > 0) try ctx.held.append(arena, .{
                            .id = issue.id,
                            .title = issue.title,
                            .why = .not_on_forge,
                            .comments = pending,
                        });
                        return;
                    }
                    if (!mine) return;
                    number = try ctx.create(issue, &loaded, hub != null);
                    if (number == null) return; // a dry run
                    fresh = !ctx.made.?.contains(issue.id);
                    rec.pending_repository = null;
                    try ctx.checkpoint(issue, &loaded);
                }
                const n = number.?;
                rec.number = n;
                rec.provider = try ctx.r.providerId(arena, n);
                if (rec.pending_repository != null) {
                    rec.pending_repository = null;
                    try ctx.checkpoint(issue, &loaded);
                }
                if (mine) try ctx.fields(issue, hub, &loaded, n, fresh);
                try ctx.comments(issue, hub, &loaded, n, fresh);
                // A pusher's reactions go with the mirror's.
                if (ctx.options.mode == .outsider) try ctx.reactions(issue, hub, &loaded, n);
            }

            fn checkpoint(ctx: *Run, issue: Issue, loaded: *Store.Loaded) Error!void {
                if (!ctx.options.dry_run) try ctx.store.save(ctx.arena, issue.id, loaded);
            }

            fn create(ctx: *Run, issue: Issue, loaded: *Store.Loaded, on_hub: bool) Error!?u64 {
                const rec = &loaded.record;
                if (ctx.options.dry_run) {
                    try ctx.note(issue, 0, .issue, .{});
                    return null;
                }
                const made = try ctx.madeByMarker(issue.created);
                if (made.get(issue.id)) |observed| {
                    rec.number = observed.number;
                    rec.provider = try ctx.r.providerId(ctx.arena, observed.number);
                    rec.title = fingerprint(observed.title);
                    rec.body = exporter.content(observed.body);
                    rec.state = exporter.stateLabel(observed.state, observed.state_reason);
                    try ctx.note(issue, observed.number, .issue, .{ .repaired = true });
                    return observed.number;
                }
                if (on_hub) return null;
                try ctx.write();
                rec.pending_repository = try ctx.r.canonical(ctx.arena);
                try ctx.checkpoint(issue, loaded);
                const m = try ctx.self.forge.createIssue(ctx.arena, .{
                    .title = issue.title,
                    .body = try text.sentIssue(ctx.arena, issue.id, issue.description),
                });
                rec.number = m.number;
                rec.provider = try ctx.r.providerId(ctx.arena, m.number);
                if (m.observed) |observed| {
                    rec.title = fingerprint(observed.title);
                    rec.body = exporter.content(observed.body);
                    rec.state = exporter.stateLabel(observed.state, observed.state_reason);
                } else {
                    rec.title = fingerprint(issue.title);
                    rec.body = fingerprint(issue.description);
                    rec.state = "open";
                }
                try ctx.note(issue, m.number, .issue, .{});
                return m.number;
            }

            fn stateOf(ctx: *Run, issue: Issue) StateOf {
                const st, const reason = exporter.desiredState(ctx.self.repo, ctx.r.forge, issue);
                return .{ st, reason, exporter.stateLabel(st, reason) };
            }

            /// Title, description and state of your own issue.
            fn fields(
                ctx: *Run,
                issue: Issue,
                hub: ?Issue,
                loaded: *Store.Loaded,
                number: u64,
                fresh: bool,
            ) Error!void {
                const rec = &loaded.record;
                var patch: ic.IssuePatch = .{};
                const want_title = fingerprint(issue.title);
                const hub_title = if (hub) |h| fingerprint(h.title) else null;
                if (!same(want_title, rec.title orelse hub_title))
                    patch.title = issue.title;
                const want_body = fingerprint(issue.description);
                const hub_body = if (hub) |h| fingerprint(h.description) else null;
                if (!same(want_body, rec.body orelse hub_body)) {
                    // The marker stays until the hub has the issue: it's
                    // what the hub takes it by.
                    patch.body = if (hub == null)
                        try text.sentIssue(ctx.arena, issue.id, issue.description)
                    else
                        issue.description;
                }
                const st, const reason, const label = ctx.stateOf(issue);
                const hub_state = if (hub) |h| ctx.stateOf(h)[2] else null;
                const baseline = rec.state orelse hub_state;
                const unchanged = if (baseline) |s| std.mem.eql(u8, s, label) else false;
                // A new issue starts open there.
                const as_made = rec.state == null and hub == null and st == .open;
                if (!unchanged and !as_made) {
                    patch.state = st;
                    patch.state_reason = reason;
                }
                if (patch.isEmpty()) return;
                // A pusher's issue the mirror posted is the mirror's to edit.
                if (ctx.options.mode == .author and !fresh and rec.title == null) {
                    const there = try ctx.self.forge.issue(ctx.arena, number);
                    if (!ctx.byMe(there.author)) return;
                }
                const observed = if (!ctx.options.dry_run) blk: {
                    try ctx.write();
                    const edited = try ctx.self.forge.editIssue(ctx.arena, number, patch);
                    break :blk edited.observed;
                } else null;
                if (patch.title != null) {
                    rec.title = if (observed) |o| fingerprint(o.title) else want_title;
                }
                if (patch.body != null) {
                    rec.body = if (observed) |o|
                        exporter.content(o.body)
                    else
                        want_body;
                }
                if (patch.state != null) rec.state = if (observed) |o|
                    exporter.stateLabel(o.state, o.state_reason)
                else
                    label;
                try ctx.checkpoint(issue, loaded);
                if (patch.title != null) {
                    try ctx.note(issue, number, .title, .{});
                }
                if (patch.body != null) try ctx.note(issue, number, .description, .{});
                if (patch.state != null) try ctx.note(issue, number, .state, .{});
            }

            /// The forge's ID of each comment, by commit (hex), from the
            /// local view's records and imports, and what was sent.
            fn forgeIds(ctx: *Run, issue: Issue, rec: *const Record) Error!IdMap {
                var ids: IdMap = .empty;
                for (issue.comments) |c| {
                    const cid = c.provider_comment_id orelse continue;
                    const id = exporter.commentNumber(ctx.r, cid) orelse continue;
                    if (c.exported_commit) |target| {
                        try ids.put(ctx.arena, target, id);
                    } else {
                        const hex = c.oid.hex();
                        try ids.put(ctx.arena, try ctx.arena.dupe(u8, hex.slice()), id);
                        if (c.sent_commit) |s| try ids.put(ctx.arena, s, id);
                    }
                }
                for (rec.comments.items) |c| {
                    const gop = try ids.getOrPut(ctx.arena, c.oid);
                    if (!gop.found_existing) gop.value_ptr.* = c.id;
                }
                return ids;
            }

            fn myNewComments(ctx: *Run, issue: Issue, hub: ?Issue, rec: *const Record) Error!u32 {
                var n: u32 = 0;
                for (issue.comments) |c| {
                    if (!isText(c) or c.deleted or c.purged or !ctx.isMe(c.author.email)) continue;
                    const hex = c.oid.hex();
                    const oid = hex.slice();
                    if (hubComment(hub, oid) != null or rec.comment(oid) != null) continue;
                    n += 1;
                }
                return n;
            }

            fn comments(
                ctx: *Run,
                issue: Issue,
                hub: ?Issue,
                loaded: *Store.Loaded,
                number: u64,
                fresh: bool,
            ) Error!void {
                const rec = &loaded.record;
                const arena = ctx.arena;
                const forge = ctx.self.forge;
                const ids = try ctx.forgeIds(issue, rec);
                var posted: ?std.StringHashMapUnmanaged(ic.Comment) = null;
                // A pusher's comments there that are theirs, not the
                // mirror's copies: read once, when one has an edit.
                var own: ?std.AutoHashMapUnmanaged(u64, void) = null;
                const author = ctx.options.mode == .author;
                var held: u32 = 0;
                for (issue.comments) |c| {
                    if (!isText(c) or !ctx.isMe(c.author.email)) continue;
                    const hex = c.oid.hex();
                    const oid = try arena.dupe(u8, hex.slice());
                    const there = hubComment(hub, oid);
                    const sent = rec.comment(oid);
                    const id = ids.get(oid);
                    if (c.deleted or c.purged) {
                        const cid = id orelse continue;
                        if (sent) |s| if (s.body == null) continue;
                        if (sent == null) if (there) |t| if (t.deleted) continue;
                        if (sent == null and there == null) continue;
                        if (author and sent == null and !(try ctx.ownThere(&own, number, cid)))
                            continue;
                        if (!ctx.options.dry_run) {
                            try ctx.write();
                            forge.deleteComment(arena, number, cid) catch |err| switch (err) {
                                error.NotFound => {},
                                else => return err,
                            };
                            try rec.setComment(arena, .{ .oid = oid, .id = cid, .body = null });
                            try ctx.checkpoint(issue, loaded);
                        }
                        try ctx.note(issue, number, .comment_delete, .{
                            .comment = c.oid,
                        });
                        continue;
                    }
                    const body = try c.currentText(arena);
                    const want = fingerprint(body);
                    if (id) |cid| {
                        const sent_same = if (sent) |s| same(want, s.body) else false;
                        const hub_same = if (there) |t|
                            same(want, fingerprint(try t.currentText(arena)))
                        else
                            false;
                        if (if (sent != null) sent_same else hub_same) continue;
                        if (sent == null and there == null) continue;
                        if (author and sent == null and !(try ctx.ownThere(&own, number, cid)))
                            continue;
                        const out = if (there == null)
                            try text.sentComment(arena, oid, body)
                        else
                            body;
                        if (!ctx.options.dry_run) {
                            try ctx.write();
                            const edited = forge.editComment(arena, number, cid, out) catch |err|
                                switch (err) {
                                    error.NotFound => continue,
                                    else => return err,
                                };
                            try rec.setComment(arena, .{
                                .oid = oid,
                                .id = cid,
                                .body = sentBody(edited, want),
                            });
                            try ctx.checkpoint(issue, loaded);
                        }
                        try ctx.note(issue, number, .comment_edit, .{
                            .comment = c.oid,
                        });
                        continue;
                    }
                    if (there != null) continue; // on the hub, not on this forge yet
                    // Someone who can push comments on a locked issue too.
                    if (issue.locked and !author) {
                        held += 1;
                        continue;
                    }
                    if (ctx.options.dry_run) {
                        try ctx.note(issue, number, .comment, .{
                            .comment = c.oid,
                        });
                        continue;
                    }
                    if (posted == null)
                        posted = if (fresh) .empty else try ctx.postedByMarker(number);
                    if (posted.?.get(oid)) |observed| {
                        const have = exporter.content(observed.body);
                        try rec.setComment(arena, .{ .oid = oid, .id = observed.id, .body = have });
                        try ctx.checkpoint(issue, loaded);
                        try ctx.note(issue, number, .comment, .{
                            .comment = c.oid,
                            .repaired = true,
                        });
                        if (!same(want, have)) {
                            const out = try text.sentComment(arena, oid, body);
                            try ctx.write();
                            const edited = try forge.editComment(arena, number, observed.id, out);
                            try rec.setComment(arena, .{
                                .oid = oid,
                                .id = observed.id,
                                .body = sentBody(edited, want),
                            });
                            try ctx.checkpoint(issue, loaded);
                            try ctx.note(issue, number, .comment_edit, .{ .comment = c.oid });
                        }
                        continue;
                    }
                    try ctx.write();
                    const out = try text.sentComment(arena, oid, body);
                    const made = try forge.createComment(arena, number, out);
                    try rec.setComment(arena, .{
                        .oid = oid,
                        .id = made.id,
                        .body = sentBody(made, want),
                    });
                    try ctx.checkpoint(issue, loaded);
                    try ctx.note(issue, number, .comment, .{
                        .comment = c.oid,
                    });
                }
                if (held > 0) try ctx.held.append(arena, .{
                    .id = issue.id,
                    .title = issue.title,
                    .why = .locked,
                    .comments = held,
                });
            }

            fn sentBody(made: ic.MadeComment, fallback: sent_mod.Fingerprint) sent_mod.Fingerprint {
                return if (made.body) |b| exporter.content(b) else fallback;
            }

            fn ownThere(
                ctx: *Run,
                own: *?std.AutoHashMapUnmanaged(u64, void),
                number: u64,
                id: u64,
            ) Error!bool {
                if (own.* == null) {
                    var found: std.AutoHashMapUnmanaged(u64, void) = .empty;
                    for (try ctx.self.forge.comments(ctx.arena, number)) |rc| {
                        if (ctx.byMe(rc.author)) try found.put(ctx.arena, rc.id, {});
                    }
                    own.* = found;
                }
                return own.*.?.contains(id);
            }

            fn postedByMarker(ctx: *Run, number: u64) Error!std.StringHashMapUnmanaged(ic.Comment) {
                var found: std.StringHashMapUnmanaged(ic.Comment) = .empty;
                for (try ctx.self.forge.comments(ctx.arena, number)) |rc| {
                    if (!ctx.byMe(rc.author)) continue;
                    const mk = text.strip(rc.body).marker orelse continue;
                    if (mk == .comment) try found.put(ctx.arena, mk.comment, rc);
                }
                return found;
            }

            /// Your reactions: those the local view has and neither the
            /// hub nor the record does go out; those the record or the
            /// hub has and the local view doesn't are taken back.
            fn reactions(
                ctx: *Run,
                issue: Issue,
                hub: ?Issue,
                loaded: *Store.Loaded,
                number: u64,
            ) Error!void {
                const rec = &loaded.record;
                const arena = ctx.arena;
                // Locked there, the forge refuses them (403): they wait,
                // as comments do.
                if (issue.locked or (hub != null and hub.?.locked)) return;
                const ids = try ctx.forgeIds(issue, rec);
                // A reaction refused for good is recorded and said once.
                var failed: ?Error = null;
                var want: std.ArrayList(sent_mod.Reaction) = .empty;
                try ctx.yours(&want, issue.reactions);
                var have: std.ArrayList(sent_mod.Reaction) = .empty;
                try have.appendSlice(arena, rec.reactions.items);
                if (hub) |h| try ctx.yours(&have, h.reactions);
                const has = sent_mod.containsReaction;
                // Reactions first, then those taken back, each once.
                inline for (.{ true, false }) |on| {
                    const from, const other = if (on)
                        .{ want.items, have.items }
                    else
                        .{ have.items, want.items };
                    for (from, 0..) |x, k| {
                        if (has(other, x) or (!on and has(from[0..k], x))) continue;
                        const cid: ?u64 = if (x.target) |t| ids.get(t) orelse continue else null;
                        if (!ctx.options.dry_run) {
                            try ctx.write();
                            const sent = if (on)
                                ctx.self.forge.react(arena, number, cid, x.emoji)
                            else
                                ctx.self.forge.unreact(arena, number, cid, x.emoji);
                            sent catch |err| switch (err) {
                                // Its comment deleted there: nothing to do.
                                // The issue gone there is the issue's.
                                error.NotFound => if (cid == null) return err,
                                // Forgejo answers one it has with 500: an
                                // earlier send that stopped took it.
                                error.BadResponse => if (!try ctx.reacted(number, cid, x.emoji, on))
                                    return err,
                                // One the instance doesn't take: said once,
                                // not sent again. Forgejo says so with 403
                                // ("'x' is not an allowed reaction"); another
                                // 403 (the token, a block) waits.
                                error.Rejected => failed = failed orelse err,
                                error.Forbidden => if (ctx.notAllowed()) {
                                    failed = failed orelse err;
                                } else return err,
                                else => return err,
                            };
                            try rec.setReaction(arena, x, on);
                            try ctx.checkpoint(issue, loaded);
                        }
                        try ctx.note(issue, number, if (on) .react else .unreact, .{
                            .comment = try oidOf(x.target, issue),
                            .emoji = x.emoji,
                        });
                    }
                }
                if (failed) |err| return err;
            }

            fn notAllowed(ctx: *Run) bool {
                const words = ctx.self.forge.problem();
                return std.mem.find(u8, words, "not an allowed reaction") != null;
            }

            /// The account's reaction `emoji` there is (`on`) or isn't.
            fn reacted(ctx: *Run, number: u64, cid: ?u64, emoji: []const u8, on: bool) Error!bool {
                const there = ctx.self.forge.reactions(ctx.arena, number, cid) catch |err|
                    switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => return false,
                    };
                for (there) |r| if (ctx.byMe(r.user) and std.mem.eql(u8, r.content, emoji))
                    return on;
                return !on;
            }

            /// Your reactions in `list`, as the forge names them.
            fn yours(
                ctx: *Run,
                out: *std.ArrayList(sent_mod.Reaction),
                list: []const issue_model.Reaction,
            ) Error!void {
                for (list) |x| {
                    if (!ctx.anyMe(x.users)) continue;
                    const target = try targetHex(ctx.arena, x.target);
                    const emoji = mirror_mod.forgeEmoji(x.emoji) orelse continue;
                    try out.append(ctx.arena, .{ .target = target, .emoji = emoji });
                }
            }

            fn anyMe(ctx: *const Run, users: []const issue_model.ReactionUser) bool {
                for (users) |u| if (ctx.isMe(u.email)) return true;
                return false;
            }
        };

        pub fn run(self: *Self, arena: Allocator, options: Options) Error!Result {
            const ident = try self.repo.backend.identity(arena);
            const account = try self.forge.me(arena);
            var ctx: Run = .{
                .self = self,
                .arena = arena,
                .options = options,
                .r = self.forge.repository(),
                .account = account,
                .email = ident.author.email,
                .store = .{ .backend = self.repo.backend, .remote = options.remote },
            };
            var failures: std.ArrayList(Failure) = .empty;
            var stopped: ?anyerror = null;
            const all = try self.repo.loadAll(arena);
            std.mem.sort(Issue, all, {}, exporter.byCreated);
            const quiet = try settled(B, self.repo, arena, options.remote);
            for (all) |issue| {
                if (options.only) |only| if (!isIn(only, issue.id)) continue;
                if (quiet.contains(issue.id)) continue;
                ctx.sendIssue(issue) catch |err| {
                    if (stops(err)) {
                        stopped = err;
                        break;
                    }
                    try failures.append(arena, .{
                        .id = issue.id,
                        .number = ctx.numberOf(issue),
                        .err = err,
                        .problem = try arena.dupe(u8, self.forge.problem()),
                    });
                };
            }
            return .{
                .repository = ctx.r,
                .account = account,
                .sent = ctx.sent.items,
                .held = ctx.held.items,
                .failures = failures.items,
                .writes = ctx.writes,
                .stopped = stopped,
                .problem = if (stopped != null) try arena.dupe(u8, self.forge.problem()) else "",
            };
        }

        fn stops(err: anyerror) bool {
            return switch (err) {
                error.WriteBudget,
                error.RateLimited,
                error.Network,
                error.NotSignedIn,
                error.ToolMissing,
                error.Canceled,
                error.OutOfMemory,
                => true,
                else => false,
            };
        }
    };
}

fn same(a: sent_mod.Fingerprint, b: ?sent_mod.Fingerprint) bool {
    const x = b orelse return false;
    return std.mem.eql(u8, &a, &x);
}

fn isText(c: Comment) bool {
    return c.kind == .comment and !c.is_merge;
}

fn targetHex(arena: Allocator, target: ?Oid) Allocator.Error!?[]const u8 {
    const t = target orelse return null;
    const hex = t.hex();
    return try arena.dupe(u8, hex.slice());
}

fn oidOf(target: ?[]const u8, issue: Issue) Allocator.Error!?Oid {
    const t = target orelse return null;
    for (issue.comments) |c| {
        const hex = c.oid.hex();
        if (std.mem.eql(u8, hex.slice(), t)) return c.oid;
    }
    return null;
}

const isIn = @import("../import/Importer.zig").contains;

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const FakeForge = @import("../import/FakeForge.zig");
const TestRepo = @import("../engine/test_repo.zig").TestRepo;

const Fixture = struct {
    fx: TestRepo = .{},
    forge: FakeForge = undefined,
    arena: Allocator = undefined,
    repo: repo_mod.Repo(GitSim) = undefined,

    const bob: object.Signature = .{
        .name = "Bob",
        .email = "bob@example.org",
        .time = 1_700_000_000,
        .tz_offset_minutes = 0,
    };

    fn setUp(t: *Fixture, seed: u64) !void {
        t.arena, _, t.repo = try t.fx.open(seed);
        t.forge = .init(t.arena);
        t.forge.account = .{ .login = "ada", .id = 7, .name = "Ada" };
    }

    fn run(t: *Fixture, options: Options) !Result {
        var s = Sender(GitSim, FakeForge).init(t.repo, &t.forge);
        var o = options;
        if (o.remote.len == 0) o.remote = "origin";
        return s.run(t.arena, o);
    }

    /// The hub has the issue as it is here now: sync fetched it.
    fn fetched(t: *Fixture, id: []const u8) !void {
        const issue = (try t.repo.find(t.arena, id)).?;
        const name = try sync_mod.recordRef(t.arena, "origin", .seen, .issues, id);
        const old = try t.repo.backend.resolveRef(name);
        try t.repo.backend.updateRefs(&.{.{
            .name = name,
            .op = if (old) |o|
                .{ .update = .{ .new = issue.tip, .old = o } }
            else
                .{ .create = issue.tip },
        }});
    }
};

test "send: your new issue, comments and reactions go once, as you; others' stay" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(71);
    const a = try t.repo.create(t.arena, .{
        .title = "Crash on start",
        .body = "It crashes.",
    }, .{});
    const said = try t.repo.comment(t.arena, a.id, .{ .text = "Same here" }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Bob's", .author = Fixture.bob }, .{});
    _ = try t.repo.react(t.arena, a.id, .{ .emoji = "+1" }, .{});
    _ = try t.repo.create(t.arena, .{ .title = "Bob's idea", .author = Fixture.bob }, .{});

    const dry = try t.run(.{ .remote = "", .dry_run = true });
    try testing.expectEqual(@as(usize, 1), dry.count(.issue));
    try testing.expectEqual(@as(usize, 0), t.forge.count());

    const r = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(@as(usize, 1), r.count(.issue));
    try testing.expectEqual(@as(usize, 1), r.count(.comment));
    try testing.expectEqual(@as(usize, 1), r.count(.react));
    try testing.expectEqual(@as(usize, 1), t.forge.count());
    const ra = t.forge.get(1).?;
    try testing.expectEqualStrings("ada", ra.author);
    try testing.expectEqualStrings(a.id, text.strip(ra.body).marker.?.issue);
    try testing.expectEqualStrings("It crashes.", text.withoutMarker(ra.body));
    try testing.expectEqual(@as(usize, 1), ra.comments.items.len);
    const hex = said.tip.hex();
    const c0 = &ra.comments.items[0];
    try testing.expectEqualStrings(hex.slice(), text.strip(c0.body).marker.?.comment);
    try testing.expectEqualStrings("Same here", text.withoutMarker(c0.body));
    try testing.expectEqual(@as(usize, 1), ra.reactions.items.len);

    const again = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(u32, 0), again.writes);
    try testing.expectEqual(@as(usize, 0), again.sent.len);

    // Edits before the hub has it keep the markers.
    _ = try t.repo.edit(t.arena, a.id, .{
        .title = "Crash on start-up",
        .description = "Always.",
    }, .{});
    _ = try t.repo.commentEvent(t.arena, a.id, .{
        .target = said.tip,
        .event = .edit,
        .text = "Same here, on 2.0",
    }, .{});
    _ = try t.repo.react(t.arena, a.id, .{ .emoji = "+1", .present = false }, .{});
    _ = try t.repo.setState(t.arena, a.id, .{ .state = .closed, .reason = "completed" }, .{});
    const e = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), e.failures.len);
    try testing.expectEqual(@as(usize, 1), e.count(.title));
    try testing.expectEqual(@as(usize, 1), e.count(.description));
    try testing.expectEqual(@as(usize, 1), e.count(.state));
    try testing.expectEqual(@as(usize, 1), e.count(.comment_edit));
    try testing.expectEqual(@as(usize, 1), e.count(.unreact));
    try testing.expectEqualStrings("Crash on start-up", ra.title);
    try testing.expectEqualStrings(a.id, text.strip(ra.body).marker.?.issue);
    try testing.expectEqualStrings("Always.", text.withoutMarker(ra.body));
    try testing.expectEqual(ic.State.closed, ra.state);
    try testing.expectEqual(@as(?ic.StateReason, null), ra.state_reason);
    try testing.expectEqualStrings("Same here, on 2.0", text.withoutMarker(c0.body));
    try testing.expect(text.strip(c0.body).marker != null);
    try testing.expectEqual(@as(usize, 0), ra.reactions.items.len);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{ .remote = "" })).writes);

    _ = try t.repo.commentEvent(t.arena, a.id, .{ .target = said.tip, .event = .delete }, .{});
    const d = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 1), d.count(.comment_delete));
    try testing.expect(ra.comments.items[0].deleted);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{ .remote = "" })).writes);
}

test "send: a create whose record a stopped run didn't write is found by its marker" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(72);
    const a = try t.repo.create(t.arena, .{ .title = "One" }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "First" }, .{});
    // me, createdBy, createIssue: the create lands, its answer doesn't.
    t.forge.fail_at = .{ .call = t.forge.calls + 2, .err = error.Network, .after = true };
    const r = try t.run(.{ .remote = "" });
    try testing.expectEqual(error.Network, r.stopped.?);
    try testing.expectEqual(@as(usize, 1), t.forge.count());
    t.forge.fail_at = null;
    const destination = t.forge.repo;
    t.forge.repo.host = "another.example";
    const redirected = try t.run(.{ .remote = "" });
    try testing.expectEqual(error.InvalidValue, redirected.failures[0].err);
    try testing.expectEqual(@as(u32, 0), redirected.writes);
    t.forge.repo = destination;
    const again = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), again.failures.len);
    try testing.expectEqual(@as(usize, 1), t.forge.count());
    try testing.expectEqual(@as(usize, 1), again.sent.len - again.count(.comment));
    try testing.expect(again.sent[0].repaired);
    try testing.expectEqual(@as(usize, 1), again.count(.comment));

    // The same for a comment.
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Second" }, .{});
    // me, createComment (postedByMarker reads first: comments).
    t.forge.fail_at = .{ .call = t.forge.calls + 2, .err = error.Network, .after = true };
    _ = try t.run(.{ .remote = "" });
    t.forge.fail_at = null;
    const c = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(u32, 0), c.writes);
    try testing.expectEqual(@as(usize, 2), t.forge.get(1).?.comments.items.len);
}

test "send: what the hub has isn't sent; an issue on the hub but not on the forge waits" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(73);
    // On the hub, not mirrored to the forge yet.
    const a = try t.repo.create(t.arena, .{ .title = "Pushed before" }, .{});
    try t.fetched(a.id);
    const local = try t.repo.comment(t.arena, a.id, .{ .text = "New here" }, .{});
    const r = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), r.sent.len);
    try testing.expectEqual(@as(usize, 1), r.held.len);
    try testing.expectEqual(Held.Why.not_on_forge, r.held[0].why);
    try testing.expectEqual(@as(usize, 0), t.forge.count());

    // Mirrored since: the hub records its number there. Only the new
    // comment goes; the title the hub has doesn't.
    const n = try t.forge.openBy("mirror-bot", "Pushed before", "");
    const ref = try repo_mod.refFor(t.arena, repo_mod.issue_ref_prefix, a.id);
    try t.repo.backend.updateRefs(&.{.{ .name = ref, .op = repo_mod.moveOp(local.tip, a.tip) }});
    const linked = try t.repo.recordExport(t.arena, a.id, .{
        .forge = "Forgejo",
        .number = n,
        .what = .{ .issue = try t.forge.repo.providerId(t.arena, n) },
    }, .{});
    try t.fetched(a.id);
    // Simulate a waiting merge: the linked copy is fetched but the local tip
    // is still the one with the unsent comment and no provider ID.
    try t.repo.backend.updateRefs(&.{.{
        .name = ref,
        .op = repo_mod.moveOp(linked, local.tip),
    }});
    const s = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), s.failures.len);
    try testing.expectEqual(@as(usize, 1), s.sent.len);
    try testing.expectEqual(@as(usize, 1), s.count(.comment));

    // Locked there: comments wait.
    _ = try t.repo.edit(t.arena, a.id, .{ .locked = true }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Held" }, .{});
    const l = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), l.sent.len);
    try testing.expectEqual(Held.Why.locked, l.held[0].why);
}

test "send: receipts do not authorize a different destination or account" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(76);
    const a = try t.repo.create(t.arena, .{ .title = "Mine" }, .{});
    _ = try t.run(.{ .remote = "" });
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Pending" }, .{});

    const repo = t.forge.repo;
    t.forge.repo.host = "another.example";
    const moved = try t.run(.{ .remote = "" });
    try testing.expectEqual(error.InvalidValue, moved.failures[0].err);
    try testing.expectEqual(@as(u32, 0), moved.writes);
    t.forge.repo = repo;

    const account = t.forge.account;
    t.forge.account.id = (account.id orelse 0) + 1;
    const switched = try t.run(.{ .remote = "" });
    try testing.expectEqual(error.InvalidValue, switched.failures[0].err);
    try testing.expectEqual(@as(u32, 0), switched.writes);
    t.forge.account = account;
    const original = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 1), original.count(.comment));
}

test "policy: what the forge wouldn't take from you fails at once" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(74);
    const mine = try t.repo.create(t.arena, .{ .title = "Mine" }, .{});
    const theirs = try t.repo.create(t.arena, .{ .title = "Bob's", .author = Fixture.bob }, .{});
    const said = try t.repo.comment(t.arena, theirs.id, .{
        .text = "Bob says",
        .author = Fixture.bob,
    }, .{});
    var p: Policy(GitSim) = .{ .emails = &.{"sim@example.invalid"} };
    var repo = t.repo;
    repo.policy = p.policy();

    // Yours: title, description, close; a label isn't.
    _ = try repo.edit(t.arena, mine.id, .{ .title = "Mine, better", .description = "Now." }, .{});
    _ = try repo.setState(t.arena, mine.id, .{ .state = .closed, .reason = "completed" }, .{});
    try testing.expectError(
        error.NotAllowedHere,
        repo.edit(t.arena, mine.id, .{ .add_labels = &.{"bug"} }, .{}),
    );
    try testing.expectError(
        error.NotAllowedHere,
        repo.create(t.arena, .{ .title = "Labeled", .labels = &.{"bug"} }, .{}),
    );
    _ = try repo.create(t.arena, .{ .title = "Plain", .body = "Text." }, .{});
    try testing.expectError(error.NotAllowedHere, repo.setDeleted(t.arena, mine.id, .{}, .{}));

    // Someone else's: comments and reactions, not their fields or text.
    _ = try repo.comment(t.arena, theirs.id, .{ .text = "Me too" }, .{});
    _ = try repo.react(t.arena, theirs.id, .{ .target = said.tip, .emoji = "+1" }, .{});
    try testing.expectError(
        error.NotAllowedHere,
        repo.edit(t.arena, theirs.id, .{ .title = "Renamed" }, .{}),
    );
    try testing.expectError(error.NotAllowedHere, repo.commentEvent(t.arena, theirs.id, .{
        .target = said.tip,
        .event = .edit,
        .text = "Not mine",
    }, .{}));

    // Locked there: no comments.
    _ = try t.repo.edit(t.arena, theirs.id, .{ .locked = true }, .{});
    try testing.expectError(
        error.NotAllowedHere,
        repo.comment(t.arena, theirs.id, .{ .text = "Again" }, .{}),
    );
    // Patches: neither made nor changed there.
    const commit = try @import("../engine/test_repo.zig").code(t.repo, t.arena, &.{}, "c\n");
    const patch: repo_mod.CreateSpec = .{ .title = "P", .patch = .{
        .base = "main",
        .revision = .{ .head = commit, .base = commit },
    } };
    try testing.expectError(error.NotAllowedHere, repo.create(t.arena, patch, .{}));
    const proposed = try t.repo.create(t.arena, patch, .{});
    try testing.expectError(
        error.NotAllowedHere,
        repo.comment(t.arena, proposed.id, .{ .text = "LGTM" }, .{}),
    );
    // Without the policy (`--local`): written here.
    _ = try t.repo.comment(t.arena, theirs.id, .{ .text = "Here only" }, .{});
}

test "waiting: what was sent and isn't back in the hub's copy" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(75);
    const a = try t.repo.create(t.arena, .{ .title = "New" }, .{});
    const b = try t.repo.create(t.arena, .{ .title = "On the hub" }, .{});
    try t.fetched(b.id);
    const n = try t.forge.openBy("mirror-bot", "On the hub", "");
    _ = try t.repo.recordExport(t.arena, b.id, .{
        .forge = "Forgejo",
        .number = n,
        .what = .{ .issue = try t.forge.repo.providerId(t.arena, n) },
    }, .{});
    try t.fetched(b.id);
    const said = try t.repo.comment(t.arena, b.id, .{ .text = "Sent" }, .{});
    try testing.expectEqual(@as(usize, 0), (try waiting(GitSim, t.repo, t.arena, "origin")).len);
    _ = try t.run(.{ .remote = "" });
    const w = try waiting(GitSim, t.repo, t.arena, "origin");
    try testing.expectEqual(@as(usize, 2), w.len);
    for (w) |x| {
        if (std.mem.eql(u8, x.id, a.id)) try testing.expect(x.new);
        if (std.mem.eql(u8, x.id, b.id)) {
            try testing.expect(!x.new);
            try testing.expect(x.hasComment(said.tip));
        }
    }
    // Back: the hub's copy is the local one.
    try t.fetched(b.id);
    try testing.expectEqual(@as(usize, 1), (try waiting(GitSim, t.repo, t.arena, "origin")).len);
}

test "as me: only to a trusted mirror, outside CI, with issue.<remote>.send unset" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(73);
    const b = t.repo.backend;
    const a = t.arena;
    try b.configAdd("remote.origin.url", "https://github.com/acme/app.git");
    const cfg = try repo_config.parse(a,
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
    );
    // No mirror named: nothing by default.
    try testing.expect(asMe(GitSim, b, a, "origin", null, false) == null);
    // Named, not trusted here: nothing.
    try testing.expect(asMe(GitSim, b, a, "origin", &cfg, false) == null);
    _ = try repo_config.trust(GitSim, a, b, cfg.defaultMirror().?);
    const on = asMe(GitSim, b, a, "origin", &cfg, false).?;
    try testing.expectEqualStrings("codeberg.org", on.repository.host);
    try testing.expect(asMe(GitSim, b, a, "origin", &cfg, true) == null);
    try testing.expect(AsMe.takes(.store) and !AsMe.takes(.env) and !AsMe.takes(.flag));
    // Off; or on, which sends in place of the push instead.
    for ([_][]const u8{ "false", "true" }) |v| {
        try b.configAdd("issue.origin.send", v);
        try testing.expect(asMe(GitSim, b, a, "origin", &cfg, false) == null);
        try b.configUnsetValue("issue.origin.send", v);
    }
    // Another remote's setting is its own.
    try b.configAdd("issue.backup.send", "false");
    try testing.expect(asMe(GitSim, b, a, "origin", &cfg, false) != null);
}

test "outgoing: what a run would send, counted without the forge" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(76);
    const r = t.forge.repo;
    const a = try t.repo.create(t.arena, .{ .title = "Mine", .body = "It crashes." }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Same here" }, .{});
    _ = try t.repo.comment(t.arena, a.id, .{ .text = "Bob's", .author = Fixture.bob }, .{});
    // On the hub and the forge: my comment goes.
    const b = try t.repo.create(t.arena, .{ .title = "On the hub", .author = Fixture.bob }, .{});
    const n = try t.forge.openBy("mirror-bot", "On the hub", "");
    _ = try t.repo.recordExport(t.arena, b.id, .{
        .forge = "Forgejo",
        .number = n,
        .what = .{ .issue = try r.providerId(t.arena, n) },
    }, .{});
    try t.fetched(b.id);
    _ = try t.repo.comment(t.arena, b.id, .{ .text = "Me too" }, .{});
    // On the hub, not on the forge yet; and someone else's new one.
    const c = try t.repo.create(t.arena, .{ .title = "Pushed" }, .{});
    try t.fetched(c.id);
    _ = try t.repo.comment(t.arena, c.id, .{ .text = "Waits" }, .{});
    _ = try t.repo.create(t.arena, .{ .title = "Bob's idea", .author = Fixture.bob }, .{});

    const before = try outgoing(GitSim, t.repo, t.arena, "origin", r, .outsider, &.{});
    try testing.expectEqual(@as(u32, 1), before.issues);
    try testing.expectEqual(@as(u32, 2), before.comments);
    const sent = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 1), sent.count(.issue));
    try testing.expectEqual(@as(usize, 2), sent.count(.comment));
    const after = try outgoing(GitSim, t.repo, t.arena, "origin", r, .outsider, &.{});
    try testing.expectEqual(@as(u32, 0), after.issues);
    try testing.expectEqual(@as(u32, 0), after.comments);
}

test "target: an untrusted default mirror gets nothing, not even when sending is on" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(74);
    const b = t.repo.backend;
    const a = t.arena;
    try b.configAdd("remote.origin.url", "https://github.com/acme/app.git");
    const cfg = try repo_config.parse(a,
        \\[mirror "evil"]
        \\    url = github:evil.example.com/o/r
    );
    try testing.expect(targetOf(GitSim, b, a, "origin", &cfg) == null);
    try testing.expect(asMe(GitSim, b, a, "origin", &cfg, false) == null);
    _ = try repo_config.trust(GitSim, a, b, cfg.defaultMirror().?);
    try testing.expectEqualStrings(
        "evil.example.com",
        targetOf(GitSim, b, a, "origin", &cfg).?.host,
    );
}

test "target: no mirror, one, several with and without a default" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(75);
    const b = t.repo.backend;
    const a = t.arena;
    try b.configAdd("remote.origin.url", "https://github.com/acme/app.git");
    // None: the remote's forge.
    const none = try repo_config.parse(a, "");
    try testing.expectEqualStrings("github.com", targetOf(GitSim, b, a, "origin", &none).?.host);
    try testing.expectEqualStrings("github.com", targetOf(GitSim, b, a, "origin", null).?.host);
    // One: that one, not the remote's forge.
    const one = try repo_config.parse(a, "[mirror \"cb\"]\n\turl = forgejo:acme/app\n");
    try testing.expectEqualStrings("cb", pickTarget(GitSim, b, a, "origin", &one).untrusted);
    _ = try repo_config.trust(GitSim, a, b, one.mirrors[0]);
    try testing.expectEqualStrings("codeberg.org", targetOf(GitSim, b, a, "origin", &one).?.host);
    // Several, no default: the one on the remote's forge.
    const several = try repo_config.parse(a, "[mirror \"cb\"]\n\turl = forgejo:acme/app\n" ++
        "[mirror \"gh\"]\n\turl = github:acme/app\n");
    try testing.expectEqualStrings("gh", pickTarget(GitSim, b, a, "origin", &several).untrusted);
    _ = try repo_config.trust(GitSim, a, b, several.mirrors[1]);
    try testing.expectEqualStrings(
        "github.com",
        targetOf(GitSim, b, a, "origin", &several).?.host,
    );
    // Several, the remote on none of them: a default is needed.
    try b.configAdd("remote.other.url", "https://example.com/x.git");
    try testing.expect(pickTarget(GitSim, b, a, "other", &several) == .no_default);
    // One whose url names no repository: said so, not that there's no forge.
    const web = try repo_config.parse(a, "[mirror \"cb\"]\n\turl = https://codeberg.org/o/r\n");
    const bad = pickTarget(GitSim, b, a, "origin", &web);
    try testing.expectEqualStrings("https://codeberg.org/o/r", bad.bad_url.url);
    try testing.expectEqualStrings(
        "the mirror cb's url 'https://codeberg.org/o/r' in `.gitissuez` names no repository " ++
            "on a forge: write it as github:owner/repo or forgejo:host/owner/repo, or let " ++
            "`git issue mirror add <web URL>` write it",
        try whyNoTarget(a, bad),
    );
    // With a default: that one.
    const chosen = try repo_config.parse(a, "[mirrors]\n\tdefault = cb\n" ++
        "[mirror \"cb\"]\n\turl = forgejo:acme/app\n[mirror \"gh\"]\n\turl = github:acme/app\n");
    try testing.expectEqualStrings(
        "codeberg.org",
        targetOf(GitSim, b, a, "origin", &chosen).?.host,
    );
    try testing.expectEqualStrings("codeberg.org", targetOf(GitSim, b, a, "other", &chosen).?.host);
}

test "send: a reaction on a comment deleted there is done; one refused is said once" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(72);
    const a = try t.repo.create(t.arena, .{ .title = "Idea" }, .{});
    const said = try t.repo.comment(t.arena, a.id, .{ .text = "Me too" }, .{});
    _ = try t.run(.{ .remote = "" });
    // The comment deleted there; a reaction to it here, and a refused one.
    t.forge.get(1).?.comments.items[0].deleted = true;
    t.forge.refused_reaction = "heart";
    _ = try t.repo.react(t.arena, a.id, .{ .emoji = "+1", .target = said.tip }, .{});
    _ = try t.repo.react(t.arena, a.id, .{ .emoji = "heart" }, .{});
    const r = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 1), r.failures.len);
    try testing.expectEqual(error.Forbidden, r.failures[0].err);
    const again = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), again.failures.len);
    try testing.expectEqual(@as(u32, 0), again.writes);
}

test "send: a reaction Forgejo has already (a send that stopped) is done" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(73);
    const a = try t.repo.create(t.arena, .{ .title = "Idea" }, .{});
    _ = try t.run(.{ .remote = "" });
    // The last send took it there, and stopped before it recorded it.
    try t.forge.reactBy(1, null, "ada", "+1");
    _ = try t.repo.react(t.arena, a.id, .{ .emoji = "+1" }, .{});
    const r = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 0), r.failures.len);
    try testing.expectEqual(@as(usize, 1), t.forge.get(1).?.reactions.items.len);
    try testing.expectEqual(@as(u32, 0), (try t.run(.{ .remote = "" })).writes);
}

test "send: a reaction a 403 that isn't the reaction's refuses waits; a locked issue's too" {
    var t: Fixture = .{};
    defer t.fx.deinit();
    try t.setUp(74);
    const a = try t.repo.create(t.arena, .{ .title = "Idea" }, .{});
    _ = try t.run(.{ .remote = "" });
    // The issue's author blocked the account there: the 403 is theirs.
    t.forge.forbidden = 1;
    _ = try t.repo.react(t.arena, a.id, .{ .emoji = "+1" }, .{});
    const blocked = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 1), blocked.failures.len);
    t.forge.forbidden = null;
    _ = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 1), t.forge.get(1).?.reactions.items.len);
    // Locked here: the reactions wait, and go once unlocked.
    _ = try t.repo.edit(t.arena, a.id, .{ .locked = true }, .{});
    _ = try t.repo.react(t.arena, a.id, .{ .emoji = "heart" }, .{});
    _ = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 1), t.forge.get(1).?.reactions.items.len);
    _ = try t.repo.edit(t.arena, a.id, .{ .locked = false }, .{});
    _ = try t.run(.{ .remote = "" });
    try testing.expectEqual(@as(usize, 2), t.forge.get(1).?.reactions.items.len);
}
