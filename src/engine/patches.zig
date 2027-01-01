//! Patches (format.md §12) over the code's branches: proposing a branch,
//! recording its new commits, following it on the remote, and closing what
//! a merged patch closes. `Repo` writes them like any issue; this works
//! out what to write. Merging is `patch_merge.zig`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("../backend/contract.zig");
const object = @import("../backend/object.zig");
const fields_fmt = @import("../format/fields.zig");
const labels_fmt = @import("../format/labels.zig");
const trailers = @import("../format/trailers.zig");
const issue_model = @import("../model/issue.zig");
const patch_model = @import("../model/patch.zig");
const projection_mod = @import("projection.zig");
const repo_config = @import("repo_config.zig");
const repo_mod = @import("repo.zig");
const pins_mod = @import("pins.zig");
const stableSort = @import("../sort.zig").stable;

const Oid = object.Oid;
const Issue = issue_model.Issue;
const NewRevision = repo_mod.NewRevision;

const heads_prefix = "refs/heads/";

/// Whether patches can be proposed and merged over this backend. Reading,
/// commenting and reviewing them works over any.
pub fn supported(comptime B: type) bool {
    return contract.hasCode(B) and contract.hasBranches(B);
}

/// A branch to be merged into another, as `Patches.propose` found it.
pub const Proposal = struct {
    /// Branch names, without `refs/heads/`.
    base: []const u8,
    /// Null when what is proposed is on no branch of its own.
    head: ?[]const u8,
    revision: NewRevision,

    /// For `CreateSpec.patch`.
    pub fn spec(p: Proposal) repo_mod.PatchSpec {
        return .{ .base = p.base, .head = p.head, .revision = p.revision };
    }
};

/// The open patch that proposes that branch for that base already.
pub fn openPatchOf(
    issues: []const Issue,
    done_states: []const []const u8,
    proposal: Proposal,
) ?*const Issue {
    const head = proposal.head orelse return null;
    for (issues) |*i| {
        const p = &(i.patch orelse continue);
        if (i.deleted or i.state.isDone(done_states)) continue;
        const name = branchName(p.head orelse continue) orelse continue;
        if (std.mem.eql(u8, name, head) and
            std.mem.eql(u8, p.base orelse "", proposal.base)) return i;
    }
    return null;
}

/// What a sync did to a patch whose branches moved.
pub const Followed = struct {
    id: []const u8,
    title: []const u8,
    what: union(enum) {
        /// The branch it comes from has new commits: recorded.
        revision: Oid,
        /// The base branch has its commits: closed as merged.
        merged: struct { by: Oid, closed: []const Closing },
    },
};

/// An issue a merge closes (`X-Closes`), and whether it can be, or was.
pub const Closing = struct {
    id: []const u8,
    title: []const u8,
    result: Result,

    pub const Result = union(enum) {
        closed,
        /// It was already, or is deleted.
        done,
        /// It isn't here.
        missing,
        /// It stays open, with the reason: open sub-issues, say.
        refused: anyerror,
    };
};

/// What merging `patch` does to the issues it closes, in the order to
/// close them: sub-issues before their parents. One with other open
/// sub-issues is refused.
pub fn closing(
    arena: Allocator,
    p: *const projection_mod.Projection,
    patch: *const patch_model.Patch,
) Allocator.Error![]Closing {
    const out = try arena.alloc(Closing, patch.closes.len);
    // Those to close, by their index in the projection.
    var set: std.AutoArrayHashMapUnmanaged(u32, usize) = .empty;
    for (patch.closes, out, 0..) |id, *c, n| {
        c.* = .{ .id = id, .title = "", .result = .missing };
        const i = p.find(id) orelse continue;
        c.title = p.issues[i].title;
        c.result = if (p.isActive(i)) .closed else .done;
        if (p.isActive(i)) try set.put(arena, i, n);
    }
    // One that stays open keeps its ancestors open.
    var changed = true;
    while (changed) {
        changed = false;
        for (set.keys(), set.values()) |i, n| {
            if (!try hasOpenBelow(arena, p, i, &set)) continue;
            out[n].result = .{ .refused = error.OpenDescendants };
            _ = set.orderedRemove(i);
            changed = true;
            break;
        }
    }
    const Deeper = struct {
        fn lessThan(x: *const projection_mod.Projection, a: Closing, b: Closing) bool {
            return depth(x, a.id) > depth(x, b.id);
        }
        fn depth(x: *const projection_mod.Projection, id: []const u8) u32 {
            return x.depth[x.find(id) orelse return 0];
        }
    };
    stableSort(Closing, out, p, Deeper.lessThan);
    return out;
}

/// Whether an open issue below `top` isn't one of `set`.
fn hasOpenBelow(
    arena: Allocator,
    p: *const projection_mod.Projection,
    top: u32,
    set: *const std.AutoArrayHashMapUnmanaged(u32, usize),
) Allocator.Error!bool {
    var stack: std.ArrayList(u32) = .empty;
    try stack.appendSlice(arena, p.children[top]);
    while (stack.pop()) |i| {
        if (p.isActive(i) and !set.contains(i)) return true;
        try stack.appendSlice(arena, p.children[i]);
    }
    return false;
}

/// The branch's ref: a name with `refs/` is one.
pub fn branchRef(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, name, "refs/")) return name;
    return std.mem.concat(arena, u8, &.{ heads_prefix, name });
}

/// The name without `refs/heads/`; null for another ref.
pub fn branchName(name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, heads_prefix)) return name[heads_prefix.len..];
    return if (std.mem.startsWith(u8, name, "refs/")) null else name;
}

/// Where a sync keeps what `branch` is on the remote. Not in
/// `refs/remotes/`: moving those unasked would defeat `git push
/// --force-with-lease`. Null for a name a ref of ours can't have.
pub fn seenBranchRef(
    arena: Allocator,
    remote_key: []const u8,
    branch: []const u8,
) Allocator.Error!?[]const u8 {
    const name = branchName(branch) orelse return null;
    const ref = try std.fmt.allocPrint(
        arena,
        "refs/issuez-sync/{s}/seen/heads/{s}",
        .{ remote_key, name },
    );
    return if (contract.isValidRefName(ref)) ref else null;
}

/// More of a branch than this isn't looked through for the merge that
/// brought a patch.
const max_walk = 10_000;

pub fn Patches(comptime B: type) type {
    const R = repo_mod.Repo(B);
    if (!supported(B)) @compileError(@typeName(B) ++ " can't show code and branches");
    return struct {
        const Self = @This();

        repo: R,
        /// The remote the patches' branches are on; null: only here.
        remote: ?[]const u8 = null,

        pub const BranchError = error{
            /// No branch, tag or commit of that name.
            NoSuchCommit,
            /// The base branch is neither on the remote nor here.
            NoSuchBase,
            /// The base branch has these commits already.
            NothingToMerge,
            /// The branch and its base have no commit in common.
            UnrelatedHistories,
        };

        pub const Error = R.Error || BranchError;

        pub fn init(repo: R, remote: ?[]const u8) Self {
            return .{ .repo = repo, .remote = remote };
        }

        fn b(self: Self) *B {
            return self.repo.backend;
        }

        /// The branch new patches go to: the one given in `.gitissuez`,
        /// else the one the remote's `HEAD` names, else `main` or `master`,
        /// whichever there is.
        pub fn defaultBase(
            self: Self,
            arena: Allocator,
            config: repo_config.Patches,
        ) Error![]const u8 {
            if (config.default_base) |name| return name;
            if (self.remote) |r| {
                const dir = try std.fmt.allocPrint(arena, "refs/remotes/{s}/", .{r});
                const head = try std.mem.concat(arena, u8, &.{ dir, "HEAD" });
                if (try self.b().symbolicRef(arena, head)) |target| {
                    const known = std.mem.startsWith(u8, target, dir) and
                        try self.tipOf(arena, target[dir.len..]) != null;
                    if (known) return target[dir.len..];
                }
            }
            for ([_][]const u8{ "main", "master" }) |name|
                if (try self.tipOf(arena, name) != null) return name;
            return error.NoSuchBase;
        }

        /// What `branch` is on the remote, as last fetched, else here. A
        /// `git fetch` and a sync keep it in refs of their own: the one
        /// that is ahead counts, and git's when they went separate ways.
        pub fn tipOf(self: Self, arena: Allocator, branch: []const u8) Error!?Oid {
            if (self.remote) |r| if (branchName(branch)) |name| {
                const ref = try std.fmt.allocPrint(arena, "refs/remotes/{s}/{s}", .{ r, name });
                const git = try self.b().commitOf(arena, ref);
                const seen = if (try seenBranchRef(arena, r, name)) |own|
                    try self.b().resolveRef(own)
                else
                    null;
                const a = git orelse seen orelse
                    return self.b().commitOf(arena, try branchRef(arena, branch));
                const c = seen orelse return a;
                return if (!a.eql(c) and try self.b().isAncestor(a, c)) c else a;
            };
            return self.b().commitOf(arena, try branchRef(arena, branch));
        }

        /// The branch `head` (null: the one checked out) to be merged into
        /// `base`. `head` may be any name of a commit: a branch here, one of
        /// the remote's, a tag, an ID.
        pub fn propose(
            self: Self,
            arena: Allocator,
            base: []const u8,
            head: ?[]const u8,
        ) Error!Proposal {
            var name: ?[]const u8 = null;
            const commit = blk: {
                if (head) |h| {
                    if (try self.b().commitOf(arena, try branchRef(arena, h))) |tip| {
                        name = branchName(h);
                        break :blk tip;
                    }
                    if (self.remote) |r| {
                        const dir = try std.mem.concat(arena, u8, &.{ r, "/" });
                        const theirs = if (std.mem.startsWith(u8, h, dir)) h[dir.len..] else h;
                        const ref = try std.fmt.allocPrint(
                            arena,
                            "refs/remotes/{s}{s}",
                            .{ dir, theirs },
                        );
                        if (try self.b().commitOf(arena, ref)) |tip| {
                            name = theirs;
                            break :blk tip;
                        }
                    }
                    break :blk try self.b().commitOf(arena, h);
                }
                if (try self.b().symbolicRef(arena, "HEAD")) |ref| name = branchName(ref);
                break :blk try self.b().commitOf(arena, "HEAD");
            } orelse return error.NoSuchCommit;
            // The base itself isn't followed: its moves are everyone's.
            if (name) |n| if (std.mem.eql(u8, n, branchName(base) orelse base) or
                !fields_fmt.isWritableRef(n))
            {
                name = null;
            };
            return .{
                .base = base,
                .head = name,
                .revision = try self.revisionOf(arena, commit, base),
            };
        }

        /// `commit` as a revision to be merged into `base`.
        pub fn revisionOf(
            self: Self,
            arena: Allocator,
            commit: Oid,
            base: []const u8,
        ) Error!NewRevision {
            const tip = (try self.tipOf(arena, base)) orelse return error.NoSuchBase;
            return self.revisionOn(arena, commit, tip);
        }

        fn revisionOn(self: Self, arena: Allocator, commit: Oid, tip: Oid) Error!NewRevision {
            if (try self.commitAt(arena, commit) == null) return error.NoSuchCommit;
            if (try self.b().isAncestor(commit, tip)) return error.NothingToMerge;
            const bases = try self.b().mergeBases(arena, tip, commit);
            if (bases.len == 0) return error.UnrelatedHistories;
            return .{ .head = commit, .base = bases[0] };
        }

        pub const Text = struct { title: []const u8, body: []const u8 };

        /// What a patch says that is one commit, for a new one without a
        /// title: the commit's subject and body, without its trailers.
        /// Null for several commits, or one without a subject.
        pub fn describe(self: Self, arena: Allocator, revision: NewRevision) Error!?Text {
            const list = try self.b().revList(arena, revision.base, revision.head, 2);
            if (list.len != 1) return null;
            const c = (try self.commitAt(arena, list[0])) orelse return null;
            const parsed = try trailers.parse(arena, c.message, .{});
            const message = repo_mod.splitMessage(textAbove(c.message, parsed.first_line));
            if (message.subject.len == 0) return null;
            // git reads a first paragraph of several lines as one.
            const title = try arena.dupe(u8, message.subject);
            std.mem.replaceScalar(u8, title, '\n', ' ');
            return .{ .title = title, .body = std.mem.trimEnd(u8, message.body, "\n") };
        }

        fn textAbove(message: []const u8, first_line: ?usize) []const u8 {
            const n = first_line orelse return message;
            var at: usize = 0;
            for (0..n) |_| at = (std.mem.findScalarPos(u8, message, at, '\n') orelse
                return message) + 1;
            return message[0..at];
        }

        /// What the branch a patch comes from is here, else on the remote.
        pub fn headTip(self: Self, arena: Allocator, head: []const u8) Error!?Oid {
            const here = try self.b().commitOf(arena, try branchRef(arena, head));
            return here orelse try self.tipOf(arena, head);
        }

        pub const UpdateSpec = struct {
            /// Null: what the branch it comes from is here, else on the
            /// remote.
            commit: ?Oid = null,
            /// Another branch to merge it into.
            base: ?[]const u8 = null,
            /// What is new, for the reviewers.
            note: ?[]const u8 = null,
            /// Issues, by full ID, that merging it closes, or no longer.
            add_closes: []const []const u8 = &.{},
            remove_closes: []const []const u8 = &.{},
            author: ?object.Signature = null,
            expect: ?Oid = null,
        };

        /// Records what the patch proposes now as a revision; nothing is
        /// written when that is its current one.
        pub fn update(
            self: Self,
            arena: Allocator,
            id: []const u8,
            spec: UpdateSpec,
            options: repo_mod.WriteOptions,
        ) Error!repo_mod.Receipt {
            const issue = (try self.repo.find(arena, id)) orelse return error.IssueDisappeared;
            const p = &(issue.patch orelse return error.NotAPatch);
            const base = spec.base orelse p.base orelse return error.NoSuchBase;
            const commit = spec.commit orelse blk: {
                if (p.head) |head| if (try self.headTip(arena, head)) |tip| break :blk tip;
                // Without its branch the rest can still change.
                if (spec.base == null and spec.add_closes.len == 0 and
                    spec.remove_closes.len == 0) return error.NoSuchCommit;
                break :blk (p.latest() orelse return error.NoSuchCommit).head;
            };
            return self.repo.update(arena, id, .{ .edit = .{
                .patch = .{
                    .revision = try self.revisionOf(arena, commit, base),
                    .base = spec.base,
                    .add_closes = spec.add_closes,
                    .remove_closes = spec.remove_closes,
                },
                .message = spec.note,
                .author = spec.author,
                .expect = spec.expect,
            } }, options);
        }

        pub const CheckedOut = struct {
            commit: Oid,
            /// Null: detached.
            branch: ?[]const u8,
            /// The branch wasn't here before.
            created: bool = false,
        };

        /// Puts a patch into the work tree: on its branch, made or moved
        /// forward when needed, or detached. An older `revision` is always
        /// detached; null is the current one.
        pub fn checkout(
            self: Self,
            arena: Allocator,
            id: []const u8,
            revision: ?Oid,
            detach: bool,
        ) (Error || CheckoutError)!CheckedOut {
            if (comptime !contract.hasCheckout(B)) return error.NoWorkTree;
            const issue = (try self.repo.find(arena, id)) orelse return error.IssueDisappeared;
            const p = &(issue.patch orelse return error.NotAPatch);
            const now = (p.latest() orelse return error.NoSuchRevision).head;
            const commit = revision orelse now;
            if (try self.commitAt(arena, commit) == null) return error.NoSuchCommit;
            if (detach or !commit.eql(now)) {
                try self.b().checkout(arena, .{ .detached = commit });
                return .{ .commit = commit, .branch = null };
            }
            const name = (try self.checkoutBranch(arena, p)) orelse
                try ownBranch(arena, issue.id);
            const ref = try branchRef(arena, name);
            const tip = (try self.b().commitOf(arena, ref)) orelse {
                try self.b().checkout(arena, .{ .create = .{ .name = name, .at = commit } });
                return .{ .commit = commit, .branch = name, .created = true };
            };
            switch (try self.b().fastForward(arena, ref, commit)) {
                // `current`: with commits that aren't proposed yet, say.
                .moved, .current => {},
                .absent, .diverged => return error.BranchDiverged,
                .in_use => return error.BranchInUse,
            }
            try self.b().checkout(arena, .{ .branch = name });
            const at = if (try self.b().isAncestor(commit, tip)) tip else commit;
            return .{ .commit = at, .branch = name };
        }

        pub const CheckoutError = error{
            /// The backend has none.
            NoWorkTree,
            /// The branch of that name here has other commits.
            BranchDiverged,
            /// Changes in the work tree it is checked out in are in the way.
            BranchInUse,
        };

        /// The branch the patch comes from, when it can have that name
        /// here. Whoever proposes picks it: never one that is someone
        /// else's here, the base or the repository's main one, say, which
        /// would move to commits nobody has looked at.
        fn checkoutBranch(
            self: Self,
            arena: Allocator,
            p: *const patch_model.Patch,
        ) Error!?[]const u8 {
            const name = branchName(p.head orelse return null) orelse return null;
            for ([_][]const u8{ branchName(p.base orelse "") orelse "", "main", "master" }) |other|
                if (std.mem.eql(u8, name, other)) return null;
            const standard = self.defaultBase(arena, .{}) catch |e| switch (e) {
                error.NoSuchBase => "",
                else => |x| return x,
            };
            if (std.mem.eql(u8, name, standard)) return null;
            // One here with none of the patch's commits is another branch
            // of that name.
            const tip = (try self.b().commitOf(arena, try branchRef(arena, name))) orelse
                return name;
            for (p.revisions) |r| {
                if (tip.eql(r.head)) return name;
                if (try self.commitAt(arena, r.head) == null) continue;
                if (try self.b().isAncestor(r.head, tip)) return name;
                const from = r.base orelse continue;
                if (try self.commitAt(arena, from) == null) continue;
                // Part of them.
                if (try self.b().isAncestor(tip, r.head) and
                    !try self.b().isAncestor(tip, from)) return name;
            }
            return null;
        }

        fn ownBranch(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(arena, "patch/{s}", .{id[0..7]});
        }

        /// The commits of a revision, oldest first: at most the newest
        /// `max`.
        pub fn commits(
            self: Self,
            arena: Allocator,
            revision: patch_model.Revision,
            max: u32,
        ) Error![]const Oid {
            return self.b().revList(arena, revision.base, revision.head, max);
        }

        // ─── Following the remote ──────────────────────────────────────

        /// The patches here, by ID: those that ever had a revision.
        fn ids(self: Self, arena: Allocator) R.Error![]const []const u8 {
            var out: std.ArrayList([]const u8) = .empty;
            const format = self.b().objectFormat();
            for (try self.b().listRefs(arena, pins_mod.ref_prefix)) |e| {
                const rest = e.name[pins_mod.ref_prefix.len..];
                const pin = pins_mod.Pin.parse(format, rest) orelse continue;
                // Sorted, so a patch's pins come together.
                if (out.items.len == 0 or !std.mem.eql(u8, out.getLast(), pin.id))
                    try out.append(arena, pin.id);
            }
            return out.items;
        }

        /// The patches a sync follows: open ones.
        fn open(self: Self, arena: Allocator) R.Error![]const Issue {
            var out: std.ArrayList(Issue) = .empty;
            for (try self.ids(arena)) |id| {
                const issue = (self.repo.find(arena, id) catch |e| switch (e) {
                    error.CorruptIssue, error.MissingParent, error.NoRoot => continue,
                    error.HistoryTooLong => continue,
                    else => |x| return x,
                }) orelse continue;
                if (issue.patch == null or issue.deleted or self.repo.isDone(issue)) continue;
                try out.append(arena, issue);
            }
            return out.items;
        }

        /// Refspecs that fetch the open patches' branches, for `follow`.
        /// Each takes any branch that begins with the name too: git fails
        /// on the exact name of a branch the remote doesn't have.
        pub fn refspecs(
            self: Self,
            arena: Allocator,
            remote_key: []const u8,
        ) R.Error![]const []const u8 {
            var out: std.array_hash_map.String(void) = .empty;
            for (try self.open(arena)) |issue| for (try refspecsOf(arena, remote_key, issue)) |s|
                try out.put(arena, s, {});
            return out.keys();
        }

        /// Those of one patch.
        pub fn refspecsOf(
            arena: Allocator,
            remote_key: []const u8,
            issue: Issue,
        ) Allocator.Error![]const []const u8 {
            const p = &issue.patch.?;
            var out: std.ArrayList([]const u8) = .empty;
            for ([_]?[]const u8{ p.base, p.head }) |branch| {
                const name = branchName(branch orelse continue) orelse continue;
                const ref = (try seenBranchRef(arena, remote_key, name)) orelse continue;
                try out.append(
                    arena,
                    try std.fmt.allocPrint(arena, "+{s}{s}*:{s}*", .{ heads_prefix, name, ref }),
                );
            }
            return out.items;
        }

        /// The branches a sync once saw whose refs leave no room for those
        /// `specs` fetch: git has no `fix/two` next to a `fix`. That one is
        /// gone on the remote then, and no open patch follows it, or the
        /// fetch would prune it.
        pub fn inTheWay(
            self: Self,
            arena: Allocator,
            remote_key: []const u8,
            specs: []const []const u8,
        ) R.Error![]const contract.RefUpdate {
            const dir = try std.fmt.allocPrint(
                arena,
                "refs/issuez-sync/{s}/seen/heads/",
                .{remote_key},
            );
            var wanted: std.ArrayList([]const u8) = .empty;
            var nested = false;
            for (specs) |s| {
                const at = std.mem.findScalar(u8, s, ':') orelse continue;
                const ref = std.mem.trimEnd(u8, s[at + 1 ..], "*");
                if (!std.mem.startsWith(u8, ref, dir)) continue;
                try wanted.append(arena, ref);
                nested = nested or std.mem.findScalar(u8, ref[dir.len..], '/') != null;
            }
            if (!nested) return &.{};
            var out: std.ArrayList(contract.RefUpdate) = .empty;
            for (try self.b().listRefs(arena, dir)) |e| {
                var blocks = false;
                for (wanted.items) |w| {
                    // Fetched itself: pruned when it is gone.
                    if (std.mem.startsWith(u8, e.name, w)) break;
                    blocks = blocks or (std.mem.startsWith(u8, w, e.name) and
                        w[e.name.len] == '/');
                } else if (blocks)
                    try out.append(arena, .{ .name = e.name, .op = .{ .delete = e.oid } });
            }
            return out.items;
        }

        /// Brings the open patches in line with their branches on the
        /// remote: a branch that moved is a new revision, and a patch whose
        /// commits are in its base is merged. `fetched` are the `refspecs`
        /// just fetched: another branch may be known from long ago, that of
        /// a patch that only came with this sync, say; the next one asks
        /// for it. Never from a local branch: that isn't published yet.
        pub fn follow(
            self: Self,
            arena: Allocator,
            remote_key: []const u8,
            fetched: []const []const u8,
        ) R.Error![]const Followed {
            var out: std.ArrayList(Followed) = .empty;
            for (try self.open(arena)) |issue| {
                const all = for (try refspecsOf(arena, remote_key, issue)) |s| {
                    if (!labels_fmt.contains(fetched, s)) break false;
                } else true;
                if (!all) continue;
                self.followOne(arena, remote_key, issue, &out) catch |e| switch (e) {
                    // One patch's problem isn't the sync's: the next one
                    // tries again.
                    error.NothingToMerge,
                    error.UnrelatedHistories,
                    error.NoSuchCommit,
                    error.NoSuchBase,
                    error.CorruptIssue,
                    error.MissingParent,
                    error.NoRoot,
                    error.HistoryTooLong,
                    error.ConcurrentModification,
                    error.IssueDisappeared,
                    error.PatchClosed,
                    error.NotAllowedHere,
                    // Whoever has a name records it.
                    error.IdentityUnknown,
                    => {},
                    else => |x| return x,
                };
            }
            return out.items;
        }

        fn followOne(
            self: Self,
            arena: Allocator,
            remote_key: []const u8,
            issue: Issue,
            out: *std.ArrayList(Followed),
        ) Error!void {
            const news = (try self.look(arena, remote_key, issue)) orelse return;
            if (news.revision) |r| {
                _ = try self.repo.update(arena, issue.id, .{ .edit = .{
                    .patch = .{ .revision = r },
                } }, .{});
                try out.append(arena, .{
                    .id = issue.id,
                    .title = issue.title,
                    .what = .{ .revision = r.head },
                });
            }
            if (news.record) |seen| self.b().updateRefs(&.{seen}) catch |e| switch (e) {
                // Another sync's, which looked at the same.
                error.RefConflict => {},
                else => |x| return x,
            };
            const m = news.merged orelse return;
            _ = try self.markMerged(arena, issue.id, m.revision, m.by, .{});
            const closed = try self.closeIssues(arena, issue.id, m.by);
            try out.append(arena, .{
                .id = issue.id,
                .title = issue.title,
                .what = .{ .merged = .{ .by = m.by, .closed = closed } },
            });
        }

        /// What the last fetch brought for an open patch.
        pub const News = struct {
            revision: ?NewRevision = null,
            /// What to remember of the branch it comes from.
            record: ?contract.RefUpdate = null,
            merged: ?struct { revision: Oid, by: Oid } = null,
        };

        /// Writes nothing. Null without its base branch or a revision.
        pub fn look(
            self: Self,
            arena: Allocator,
            remote_key: []const u8,
            issue: Issue,
        ) Error!?News {
            const p = &issue.patch.?;
            const base = (try self.seenTip(arena, remote_key, p.base)) orelse return null;
            const now = p.latest() orelse return null;
            var out: News = .{};
            if (try self.seenTip(arena, remote_key, p.head)) |head| {
                const record = try std.fmt.allocPrint(
                    arena,
                    "refs/issuez-sync/{s}/followed/patches/{s}",
                    .{ remote_key, issue.id },
                );
                const last = try self.b().resolveRef(record);
                out.revision = try self.newerRevision(arena, p, now, head, last, base);
                if (last == null or !last.?.eql(head))
                    out.record = .{ .name = record, .op = repo_mod.moveOp(last, head) };
            }
            const head = if (out.revision) |r| r.head else now.head;
            // Merged before and open again: its merge was reverted, say.
            // The base has these commits for good, so they say nothing.
            if (p.merged_revision) |m| if (m.eql(head)) return out;
            if (try self.commitAt(arena, head) == null) return out;
            if (!try self.b().isAncestor(head, base)) return out;
            const by = try self.mergedBy(arena, head, base);
            out.merged = .{ .revision = head, .by = by.commit };
            return out;
        }

        fn seenTip(
            self: Self,
            arena: Allocator,
            remote_key: []const u8,
            branch: ?[]const u8,
        ) Error!?Oid {
            const ref = (try seenBranchRef(arena, remote_key, branch orelse return null)) orelse
                return null;
            return self.b().resolveRef(ref);
        }

        /// The revision to record for the branch at `head` on the remote,
        /// which was `last` when a sync looked last. Null when the patch has
        /// it as its current one, or the branch didn't move. Seen for the
        /// first time, it must continue the patch, else it may be older
        /// than it. And while the patch is ahead of the branch (`update`
        /// recorded commits not pushed yet), what it knows is no news.
        fn newerRevision(
            self: Self,
            arena: Allocator,
            p: *const patch_model.Patch,
            now: patch_model.Revision,
            head: Oid,
            last: ?Oid,
            base: Oid,
        ) Error!?NewRevision {
            if (head.eql(now.head)) return null;
            // Without its commits here it can't be compared.
            const here = try self.commitAt(arena, now.head) != null;
            const continues = here and try self.b().isAncestor(now.head, head);
            const was = last orelse if (continues) now.head else return null;
            if (was.eql(head)) return null;
            if (!was.eql(now.head) and
                (p.revision(head) != null or
                    (here and try self.b().isAncestor(head, now.head)))) return null;
            if (!try self.b().isAncestor(head, base)) return try self.revisionOn(arena, head, base);
            // Pushed and merged since the last sync. Not when the branch
            // was only set to its base's commits.
            if (!continues) return null;
            const by = try self.mergedBy(arena, head, base);
            const same_base: NewRevision = .{ .head = head, .base = now.base orelse return null };
            const before = by.before orelse return same_base;
            return self.revisionOn(arena, head, before) catch |e| switch (e) {
                error.NothingToMerge => same_base,
                else => |x| return x,
            };
        }

        /// The commit on the branch at `tip` that brought `head` in, and
        /// what the branch was before; `head` itself when the branch was
        /// fast-forwarded.
        pub fn mergedBy(
            self: Self,
            arena: Allocator,
            head: Oid,
            tip: Oid,
        ) Error!struct { commit: Oid, before: ?Oid = null } {
            const since = try self.b().revList(arena, head, tip, max_walk);
            // Which of them have `head`: parents come first.
            var has: std.AutoHashMapUnmanaged([Oid.max_byte_len]u8, []const Oid) = .empty;
            for (since) |oid| {
                const c = (try self.commitAt(arena, oid)) orelse continue;
                for (c.parents) |parent| if (parent.eql(head) or has.contains(parent.bytes)) {
                    try has.put(arena, oid.bytes, c.parents);
                    break;
                };
            }
            var at = tip;
            while (has.get(at.bytes)) |parents| {
                if (parents[0].eql(head)) return .{ .commit = head };
                if (!has.contains(parents[0].bytes)) return .{ .commit = at, .before = parents[0] };
                at = parents[0];
            }
            return .{ .commit = if (at.eql(tip)) head else at };
        }

        /// Null when the object isn't here or isn't a commit.
        pub fn commitAt(self: Self, arena: Allocator, oid: Oid) Error!?object.Commit {
            const o = (try self.b().readObject(arena, oid)) orelse return null;
            if (o.kind != .commit) return null;
            return object.Commit.parse(arena, self.b().objectFormat(), o.data) catch |e|
                switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    error.InvalidCommit => null,
                };
        }

        // ─── Merged ────────────────────────────────────────────────────

        /// Closes the patch as merged by the commit `by`.
        fn markMerged(
            self: Self,
            arena: Allocator,
            id: []const u8,
            revision: Oid,
            by: Oid,
            options: repo_mod.WriteOptions,
        ) Error!repo_mod.Receipt {
            return self.repo.update(arena, id, .{
                .edit = try mergedEdit(arena, revision, by),
            }, options);
        }

        /// The edit that closes a patch as merged.
        pub fn mergedEdit(arena: Allocator, revision: Oid, by: Oid) Error!repo_mod.EditSpec {
            const hex = try by.hexAlloc(arena);
            return .{
                .state = .closed,
                .reason = patch_model.merged_reason,
                .fixed_by = hex,
                .patch = .{ .merged_revision = revision },
                .message = try std.fmt.allocPrint(arena, "Merged in {s}", .{hex[0..7]}),
            };
        }

        /// Closes the issues patch `id` closes, as fixed by the commit
        /// `by`. One that can't be closed stays open, and says why.
        pub fn closeIssues(
            self: Self,
            arena: Allocator,
            id: []const u8,
            by: Oid,
        ) Error![]const Closing {
            const issue = (try self.repo.find(arena, id)) orelse return &.{};
            const p = &(issue.patch orelse return &.{});
            if (p.closes.len == 0) return &.{};
            const all = try self.repo.loadForGuards(arena);
            const projected = try projection_mod.build(arena, all, .{
                .max_depth = self.repo.limits.max_depth,
                .done_states = self.repo.doneStates(),
            });
            const out = try closing(arena, &projected, p);
            const hex = try by.hexAlloc(arena);
            for (out) |*c| {
                if (c.result != .closed) continue;
                _ = self.repo.setState(arena, c.id, .{
                    .state = .closed,
                    .reason = "completed",
                    .fixed_by = hex,
                }, .{}) catch |e| {
                    if (e == error.OutOfMemory or std.mem.eql(u8, @errorName(e), "Canceled"))
                        return e;
                    c.result = .{ .refused = e };
                };
            }
            return out;
        }
    };
}

// ─── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const T = @import("test_repo.zig");
const Hub = T.Hub;

test "propose: branches by name, their merge base, and what is no patch" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub: Hub = .init(arena);
    const a = try hub.on(0);
    const one = try a.code(&.{}, "one\n");
    const two = try a.code(&.{one}, "two\n");
    const fix = try a.code(&.{one}, "fix\n");
    const alone = try a.code(&.{}, "alone\n");
    try a.set("refs/heads/fix", fix);
    // Neither here nor there.
    try testing.expectError(error.NoSuchBase, a.patches.defaultBase(arena, .{}));
    try testing.expectError(error.NoSuchBase, a.patches.propose(arena, "main", "fix"));
    try a.set("refs/heads/main", two);
    try testing.expectEqualStrings("main", try a.patches.defaultBase(arena, .{}));
    const by_config = try a.patches.defaultBase(arena, .{ .default_base = "dev" });
    try testing.expectEqualStrings("dev", by_config);

    var p = try a.patches.propose(arena, "main", "fix");
    try testing.expectEqualStrings("fix", p.head.?);
    try testing.expect(p.revision.head.eql(fix) and p.revision.base.eql(one));
    // By its ID: on no branch to follow. From the remote: on that one.
    p = try a.patches.propose(arena, "main", try fix.hexAlloc(arena));
    try testing.expect(p.head == null and p.revision.head.eql(fix));
    try a.set("refs/remotes/origin/theirs", fix);
    for ([_][]const u8{ "origin/theirs", "theirs" }) |name| {
        p = try a.patches.propose(arena, "main", name);
        try testing.expectEqualStrings("theirs", p.head.?);
    }
    // The remote's base counts, not the local one.
    try a.set("refs/remotes/origin/main", one);
    p = try a.patches.propose(arena, "main", null);
    try testing.expect(p.head == null and p.revision.head.eql(two) and p.revision.base.eql(one));

    try a.set("refs/heads/old", one);
    try a.set("refs/heads/alone", alone);
    try testing.expectError(error.NothingToMerge, a.patches.propose(arena, "main", "old"));
    try testing.expectError(error.UnrelatedHistories, a.patches.propose(arena, "main", "alone"));
    try testing.expectError(error.NoSuchCommit, a.patches.propose(arena, "main", "nope"));

    // What it says by itself: one commit's message, not its trailers.
    const signed = "Faster ls\nand tree\n\nTwo\nlines.\n\nSigned-off-by: A <a@e.x>\n";
    p.revision = .{ .base = one, .head = try a.code(&.{one}, signed) };
    const says = (try a.patches.describe(arena, p.revision)).?;
    try testing.expectEqualStrings("Faster ls and tree", says.title);
    try testing.expectEqualStrings("Two\nlines.", says.body);
    p.revision.head = try a.code(&.{p.revision.head}, "two\n");
    try testing.expect(try a.patches.describe(arena, p.revision) == null);

    // Its revisions: from the local branch, written once.
    const new = try a.sync.repo.create(arena, .{
        .title = "Fix",
        .patch = (try a.patches.propose(arena, "main", "fix")).spec(),
    }, .{});
    try testing.expect(!(try a.patches.update(arena, new.id, .{}, .{})).wrote);
    const more = try a.code(&.{fix}, "more\n");
    try a.set("refs/heads/fix", more);
    const got = try a.patches.update(arena, new.id, .{ .note = "Handles nulls too" }, .{});
    try testing.expect(got.wrote);
    const issue = try a.patch(new.id);
    try testing.expect(issue.patch.?.latest().?.head.eql(more));
    const said = try a.patches.commits(arena, issue.patch.?.latest().?, 10);
    try testing.expect(said.len == 2 and said[0].eql(fix) and said[1].eql(more));
    // Another base: its merge base is recorded with it.
    try a.set("refs/heads/dev", fix);
    _ = try a.patches.update(arena, new.id, .{ .base = "dev" }, .{});
    const on_dev = (try a.patch(new.id)).patch.?;
    try testing.expectEqualStrings("dev", on_dev.base.?);
    try testing.expect(on_dev.latest().?.base.?.eql(fix) and on_dev.revisions.len == 2);
}

test "follow: a branch that moved on the remote is a revision, never a local one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub: Hub = .init(arena);
    var a = try hub.on(0);
    const main = try a.code(&.{}, "main\n");
    const one = try a.code(&.{main}, "one\n");
    const two = try a.code(&.{one}, "two\n");
    try a.publish("main", main);
    try a.publish("fix", one);
    try a.set("refs/remotes/origin/main", main);
    try a.set("refs/heads/fix", one);
    const p = try a.sync.repo.create(arena, .{
        .title = "Fix",
        .patch = (try a.patches.propose(arena, "main", "fix")).spec(),
    }, .{});
    const quiet = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), quiet.merge.patches.len);
    try a.done();
    var b = try hub.on(1);
    _ = try b.sync.sync(arena, "origin", .{});
    try b.done();

    // Moved here only: not published, so no revision.
    a = try hub.on(0);
    try a.set("refs/heads/fix", two);
    var r = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), r.merge.patches.len);
    // Recorded on purpose before the push: the branch, still behind, is no
    // news, nor is it when it catches up.
    _ = try a.patches.update(arena, p.id, .{}, .{});
    r = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), r.merge.patches.len);
    try testing.expect((try a.patch(p.id)).patch.?.latest().?.head.eql(two));
    try a.publish("fix", two);
    r = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), r.merge.patches.len);
    try a.done();

    // Force-pushed: whoever syncs first records it, the other gets it.
    b = try hub.on(1);
    _ = try b.sync.sync(arena, "origin", .{});
    const rebased = try b.code(&.{main}, "two, better\n");
    try b.publish("fix", rebased);
    r = try b.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 1), r.merge.patches.len);
    try testing.expect(r.merge.patches[0].what.revision.eql(rebased));
    try testing.expectEqual(@as(usize, 1), r.push.revisions);
    try b.done();
    a = try hub.on(0);
    r = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), r.merge.patches.len);
    var now = (try a.patch(p.id)).patch.?;
    try testing.expect(now.latest().?.head.eql(rebased) and now.latest().?.base.?.eql(main));
    try testing.expectEqual(@as(usize, 3), now.revisions.len);

    // Set back to an earlier commit: that is a move too.
    try a.publish("fix", one);
    r = try a.sync.sync(arena, "origin", .{});
    try testing.expect(r.merge.patches[0].what.revision.eql(one));
    // Set to the base: nothing to merge, so no revision.
    try a.publish("fix", main);
    r = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), r.merge.patches.len);
    now = (try a.patch(p.id)).patch.?;
    try testing.expect(now.latest().?.head.eql(one) and now.revisions.len == 3);
}

test "follow: a patch whose commits aren't here stops no sync" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub: Hub = .init(arena);
    const a = try hub.on(0);
    const repo = a.sync.repo;
    const main = try a.code(&.{}, "main\n");
    const one = try a.code(&.{main}, "one\n");
    const two = try a.code(&.{one}, "two\n");
    try a.publish("main", main);
    try a.publish("fix", one);
    try a.set("refs/remotes/origin/main", main);
    try a.set("refs/heads/fix", one);
    const p = try repo.create(arena, .{
        .title = "Fix",
        .patch = (try a.patches.propose(arena, "main", "fix")).spec(),
    }, .{});
    _ = try a.sync.sync(arena, "origin", .{});
    // A tool that knows no pins recorded what it never sent.
    const lost = "1111111111111111111111111111111111111111";
    const name = try repo_mod.refNameOf(arena, p.id);
    const message = "Rebase\n\nX-Revision: " ++ lost ++ "\nX-Revision-Base: " ++ lost ++ "\n";
    const who = try a.sim.identity(arena);
    try a.set(name, try repo.writeCommit(arena, &.{p.tip}, who, message));
    var r = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), r.merge.patches.len);
    try testing.expectEqualStrings(lost, (try a.patch(p.id)).patch.?.latest().?.head.hex().slice());
    // The next push is a revision again.
    try a.publish("fix", two);
    r = try a.sync.sync(arena, "origin", .{});
    try testing.expect(r.merge.patches[0].what.revision.eql(two));
}

test "follow: a patch whose commits are in its base is merged, and closes its issues" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub: Hub = .init(arena);
    const a = try hub.on(0);
    const repo = a.sync.repo;
    const main = try a.code(&.{}, "main\n");
    const one = try a.code(&.{main}, "one\n");
    const two = try a.code(&.{one}, "two\n");
    const other = try a.code(&.{main}, "other\n");
    try a.publish("main", main);
    try a.publish("fix", one);
    try a.set("refs/remotes/origin/main", main);
    try a.set("refs/remotes/origin/fix", one);
    const bug = try repo.create(arena, .{ .title = "Bug" }, .{});
    const part = try repo.create(arena, .{ .title = "Part", .parent = bug.id }, .{});
    const epic = try repo.create(arena, .{ .title = "Epic" }, .{});
    _ = try repo.create(arena, .{ .title = "Open", .parent = epic.id }, .{});
    var spec = (try a.patches.propose(arena, "main", "fix")).spec();
    spec.closes = &.{ bug.id, part.id, epic.id };
    const p = try repo.create(arena, .{ .title = "Fix", .patch = spec }, .{});
    _ = try a.sync.sync(arena, "origin", .{});

    // One more commit, pushed and merged by git before any sync saw it.
    const merge = try a.code(&.{ other, two }, "Merge fix\n");
    const later = try a.code(&.{merge}, "later\n");
    try a.publish("fix", two);
    try a.publish("main", later);
    const r = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 2), r.merge.patches.len);
    try testing.expect(r.merge.patches[0].what.revision.eql(two));
    const merged = r.merge.patches[1].what.merged;
    try testing.expect(merged.by.eql(merge));
    try testing.expectEqual(@as(usize, 3), merged.closed.len);
    for (merged.closed) |c| if (std.mem.eql(u8, c.id, epic.id)) {
        try testing.expectEqual(error.OpenDescendants, c.result.refused);
    } else try testing.expect(c.result == .closed);
    const i = try a.patch(p.id);
    try testing.expect(patch_model.isMerged(&i) and i.patch.?.merged_revision.?.eql(two));
    try testing.expect(i.patch.?.latest().?.base.?.eql(main));
    try testing.expectEqualStrings(try merge.hexAlloc(arena), i.field("Fixed-By").?);
    const closed = (try repo.find(arena, bug.id)).?;
    try testing.expectEqualStrings("completed", closed.field("Reason").?);
    try testing.expectEqualStrings(try merge.hexAlloc(arena), closed.field("Fixed-By").?);
    // Once.
    const again = try a.sync.sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 0), again.merge.patches.len + again.push.pushed);

    // Fast-forwarded: no commit of its own brought it.
    const three = try a.code(&.{later}, "three\n");
    try a.publish("next", three);
    try a.set("refs/remotes/origin/next", three);
    try a.set("refs/remotes/origin/main", later);
    const q = try repo.create(arena, .{
        .title = "Next",
        .patch = (try a.patches.propose(arena, "main", "next")).spec(),
    }, .{});
    _ = try a.sync.sync(arena, "origin", .{});
    try a.publish("main", try a.code(&.{three}, "four\n"));
    _ = try a.sync.sync(arena, "origin", .{});
    const j = try a.patch(q.id);
    try testing.expect(patch_model.isMerged(&j));
    try testing.expectEqualStrings(try three.hexAlloc(arena), j.field("Fixed-By").?);

    // Opened again, after a revert say: main has its commits for good, so
    // only new ones close it.
    _ = try repo.setState(arena, q.id, .{ .state = .open }, .{});
    _ = try a.sync.sync(arena, "origin", .{});
    try testing.expect((try a.patch(q.id)).state == .open);
    const better = try a.code(&.{three}, "three, better\n");
    try a.publish("next", better);
    try a.publish("main", try a.code(&.{ try a.code(&.{three}, "four\n"), better }, "Merge\n"));
    _ = try a.sync.sync(arena, "origin", .{});
    const k = try a.patch(q.id);
    try testing.expect(patch_model.isMerged(&k));
    try testing.expect(k.patch.?.merged_revision.?.eql(better));
    // Opened again and given up: closed, not merged.
    _ = try repo.setState(arena, q.id, .{ .state = .open }, .{});
    _ = try repo.setState(arena, q.id, .{ .state = .closed }, .{});
    const given_up = try a.patch(q.id);
    try testing.expect(given_up.state == .closed and !patch_model.isMerged(&given_up));
}

test "the remote's tip is the newer of what git and a sync fetched" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub: Hub = .init(arena);
    const a = try hub.on(0);
    const one = try a.code(&.{}, "one\n");
    const two = try a.code(&.{one}, "two\n");
    const other = try a.code(&.{one}, "other\n");
    const git = "refs/remotes/origin/main";
    const seen = "refs/issuez-sync/origin/seen/heads/main";
    try a.set("refs/heads/main", other);
    try testing.expect((try a.patches.tipOf(arena, "main")).?.eql(other));
    try a.set(seen, one);
    try testing.expect((try a.patches.tipOf(arena, "main")).?.eql(one));
    try a.set(git, two);
    try testing.expect((try a.patches.tipOf(arena, "main")).?.eql(two));
    try a.set(git, one);
    try a.set(seen, two);
    try testing.expect((try a.patches.tipOf(arena, "main")).?.eql(two));
    // Force-pushed in between: git's, which the user sees.
    try a.set(git, other);
    try testing.expect((try a.patches.tipOf(arena, "main")).?.eql(other));
}

test "checkout: never onto a branch here that isn't the patch's" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub: Hub = .init(arena);
    const a = try hub.on(0);
    const old = try a.code(&.{}, "old\n");
    const dev = try a.code(&.{old}, "dev\n");
    const fix = try a.code(&.{dev}, "fix\n");
    const more = try a.code(&.{fix}, "more\n");
    try a.set("refs/heads/dev", dev);
    const Case = struct { head: []const u8, here: ?Oid, own: bool };
    for ([_]Case{
        .{ .head = "fix", .here = null, .own = false },
        .{ .head = "fix", .here = fix, .own = false },
        // Part of it, and one commit more.
        .{ .head = "fix", .here = more, .own = false },
        // Whoever proposed it came from their main, or has a name the one
        // who looks at it uses for something else.
        .{ .head = "main", .here = old, .own = true },
        .{ .head = "main", .here = null, .own = true },
        .{ .head = "dev", .here = dev, .own = true },
        .{ .head = "wip", .here = old, .own = true },
    }) |c| {
        const p: patch_model.Patch = .{
            .author = undefined,
            .base = "dev",
            .head = c.head,
            .revisions = &.{.{
                .head = fix,
                .base = dev,
                .recorded_in = undefined,
                .author = undefined,
            }},
            .current = 0,
        };
        const ref = try branchRef(arena, c.head);
        if (c.here) |to| try a.set(ref, to);
        const got = try a.patches.checkoutBranch(arena, &p);
        try testing.expectEqual(c.own, got == null);
        if (c.here != null and !std.mem.eql(u8, c.head, "dev"))
            try a.sim.updateRefs(&.{.{ .name = ref, .op = .{ .delete = c.here.? } }});
    }
}

test "a branch gone from the remote makes way for one below its name" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var hub: Hub = .init(arena);
    const a = try hub.on(0);
    const one = try a.code(&.{}, "one\n");
    const dir = "refs/issuez-sync/origin/seen/heads/";
    for ([_][]const u8{ "fix", "fixes", "a/b", "main" }) |name|
        try a.set(try std.mem.concat(arena, u8, &.{ dir, name }), one);
    const spec = "+refs/heads/{s}*:" ++ dir ++ "{s}*";
    const Case = struct { wants: []const []const u8, goes: []const []const u8 };
    for ([_]Case{
        .{ .wants = &.{ "main", "fix" }, .goes = &.{} },
        .{ .wants = &.{"fix/two"}, .goes = &.{"fix"} },
        .{ .wants = &.{ "a/b/c/d", "fix/two/x" }, .goes = &.{ "a/b", "fix" } },
        // Fetched too, so git prunes it.
        .{ .wants = &.{ "fix/two", "fix" }, .goes = &.{} },
        .{ .wants = &.{"a/bc"}, .goes = &.{} },
    }) |c| {
        var specs: std.ArrayList([]const u8) = .empty;
        for (c.wants) |w|
            try specs.append(arena, try std.fmt.allocPrint(arena, spec, .{ w, w }));
        const got = try a.patches.inTheWay(arena, "origin", specs.items);
        try testing.expectEqual(c.goes.len, got.len);
        for (c.goes, got) |name, u| {
            try testing.expectEqualStrings(name, u.name[dir.len..]);
            try testing.expect(u.op.delete.eql(one));
        }
    }
}
