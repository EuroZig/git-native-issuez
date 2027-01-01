//! Merging a patch (format.md §12). With a remote the merge is built on
//! what its base branch is there now, without a work tree, and pushed with
//! the closed patch in one atomic push: when the remote refuses, nothing
//! changed. Only then the refs here follow. Without a remote the base
//! branch here is merged into.

const std = @import("std");
const Allocator = std.mem.Allocator;
const code_mod = @import("code.zig");
const contract = @import("../backend/contract.zig");
const object = @import("../backend/object.zig");
const trailers = @import("../format/trailers.zig");
const issue_model = @import("../model/issue.zig");
const patch_model = @import("../model/patch.zig");
const patches_mod = @import("patches.zig");
const projection_mod = @import("projection.zig");
const repo_config = @import("repo_config.zig");
const repo_mod = @import("repo.zig");
const sync_mod = @import("sync.zig");

const Oid = object.Oid;
const Issue = issue_model.Issue;
const Closing = patches_mod.Closing;

/// How the commits get into the base branch.
pub const Strategy = enum {
    /// A merge commit, always.
    merge,
    /// One commit with all changes, by the author of the first.
    squash,
    /// Each commit again on top of the base, with its author and message;
    /// merges among them are left out.
    rebase,
    /// The base branch moves to the patch's head, or it isn't merged.
    ff_only,

    pub const default: Strategy = .merge;

    /// As options and JSON have it.
    pub fn text(s: Strategy) []const u8 {
        return switch (s) {
            .ff_only => "ff-only",
            else => @tagName(s),
        };
    }

    pub fn parse(s: []const u8) ?Strategy {
        for (std.enums.values(Strategy)) |v| if (std.mem.eql(u8, s, v.text())) return v;
        return null;
    }
};

/// The rules a merge keeps to.
pub const RulesFrom = union(enum) {
    /// These, whatever the repository says: a host with its own.
    exactly: patch_model.Rules,
    /// `.gitissuez`'s on the base branch, or these where it sets none: the
    /// work tree's, say. Not the other way round: with the patch checked
    /// out, that file is the patch's, which can't loosen its own rules.
    base_or: patch_model.Rules,

    pub const default: RulesFrom = .{ .base_or = .{} };
};

pub const Spec = struct {
    strategy: Strategy = .default,
    /// The revision looked at. Null: the current one here, before the
    /// remote is asked. When the patch has another by then, it isn't
    /// merged.
    revision: ?Oid = null,
    rules: RulesFrom = .default,
    /// Merge despite missing approvals, change requests and open blockers.
    force: bool = false,
    /// The message of the merge or the squashed commit. Null: "Merge patch
    /// 1a2b3c4: title", or the patch's title and description.
    message: ?[]const u8 = null,
    /// Delete the branch it comes from, on the remote and here, if it is
    /// still at the revision merged.
    delete_head: bool = false,
    /// Who merges.
    author: ?object.Signature = null,
    progress: ?sync_mod.Progress = null,
};

pub const Outcome = union(enum) {
    merged: Merged,
    /// Never empty.
    refused: []const patch_model.Obstacle,
    /// The files that conflict with the base branch.
    conflicts: []const []const u8,
    /// The patch has this revision now, not the one to be merged.
    superseded: Oid,
};

pub const Merged = struct {
    /// The merge, the last commit written, or the head itself.
    by: Oid,
    revision: Oid,
    /// The branch's name.
    base: []const u8,
    /// The base branch had it already, by a plain `git merge` say: only
    /// the patch was closed.
    found: bool = false,
    /// What became of the base branch here; null when it is the one
    /// merged into, or nothing was written.
    local: ?contract.FastForward = null,
    closes: []const Closing = &.{},
    /// Merged, but this went wrong after: the next sync sends the rest.
    trouble: ?anyerror = null,
    head_branch: ?struct {
        name: []const u8,
        /// Null without a remote.
        remote: ?contract.DeleteBranch,
        here: contract.DeleteBranch,
    } = null,
};

/// What a merge would do as far as is known here, without asking the
/// remote.
pub const Preview = struct {
    obstacles: []const patch_model.Obstacle,
    /// The base branch has it already.
    contained: bool,
    /// Null when it can't be told: no such base branch, commits that
    /// aren't here or have nothing in common with it, a git too old.
    conflicts: ?[]const []const u8,
    closes: []const Closing,
};

/// How often the remote may move under a merge.
const max_rounds = 4;
/// More commits aren't rebased or read for a squash's authors.
const max_commits = 1000;

pub fn PatchMerge(comptime B: type) type {
    const R = repo_mod.Repo(B);
    const P = patches_mod.Patches(B);
    const S = sync_mod.Sync(B);
    return struct {
        const Self = @This();

        repo: R,
        /// Null: merge into the branch here.
        remote: ?[]const u8,

        pub const Error = P.Error || S.Error || error{
            /// The backend's git can't merge without a work tree.
            MergeUnsupported,
            /// `ff_only`, and the base branch has commits the patch doesn't.
            NotFastForward,
            /// The remote's copy of the patch and this one can't be merged,
            /// so it can't be closed there.
            PatchQuarantined,
            /// Changes in the base branch's work tree are in the way.
            BaseInUse,
            /// Too many commits for this way to merge.
            TooManyCommits,
        };

        pub fn init(repo: R, remote: ?[]const u8) Self {
            return .{ .repo = repo, .remote = remote };
        }

        fn b(self: Self) *B {
            return self.repo.backend;
        }

        fn patches(self: Self) P {
            return .init(self.repo, self.remote);
        }

        pub fn preview(
            self: Self,
            arena: Allocator,
            id: []const u8,
            rules: RulesFrom,
        ) Error!Preview {
            const issue = try self.patch(arena, id);
            const p = &issue.patch.?;
            const projected = try self.project(arena);
            const at = projected.find(issue.id) orelse return error.IssueDisappeared;
            const on = if (p.base) |base| try self.patches().tipOf(arena, base) else null;
            var out: Preview = .{
                .obstacles = try projected.patchObstacles(
                    arena,
                    at,
                    try self.rulesAt(arena, on, rules),
                ),
                .contained = false,
                .conflicts = null,
                .closes = try patches_mod.closing(arena, &projected, p),
            };
            const now = p.latest() orelse return out;
            const tip = on orelse return out;
            if (try self.patches().commitAt(arena, now.head) == null) return out;
            out.contained = try self.b().isAncestor(now.head, tip);
            if ((try self.b().mergeBases(arena, tip, now.head)).len == 0) return out;
            out.conflicts = if (out.contained) &.{} else switch (self.b().mergeCommits(arena, .{
                .ours = tip,
                .theirs = now.head,
            }) catch |e| switch (e) {
                error.MergeUnsupported => return out,
                else => |x| return x,
            }) {
                .tree => &.{},
                .conflicts => |paths| paths,
            };
            return out;
        }

        /// `options.dry_run`: everything up to the push, and says what would
        /// be merged. That takes a fetch, and what others wrote on issues
        /// comes with it, but this writes nothing of its own.
        pub fn merge(
            self: Self,
            arena: Allocator,
            id: []const u8,
            spec: Spec,
            options: repo_mod.WriteOptions,
        ) Error!Outcome {
            const before = try self.patch(arena, id);
            const want = spec.revision orelse
                (before.patch.?.latest() orelse return .{ .refused = &.{.no_revision} }).head;
            try self.repo.checkPolicyOf(arena, before.id, .{
                .edit = try P.mergedEdit(arena, want, want),
            });
            if (self.remote == null) return self.mergeHere(arena, before.id, want, spec, options);

            const sync = S.fromRepo(self.repo);
            const remote = self.remote.?;
            for (0..max_rounds) |_| {
                // Its branches in any case: a sync asks for those of the
                // patches it knew as open.
                const asked = try self.patch(arena, before.id);
                const got = try sync.merge(arena, remote, .{
                    .progress = spec.progress,
                    .also_fetch = try P.refspecsOf(arena, try self.remoteKey(arena), asked),
                    .follow = !options.dry_run,
                });
                for (got.patches) |f| if (std.mem.eql(u8, f.id, before.id)) switch (f.what) {
                    .revision => {},
                    .merged => |m| {
                        // It was closed by the sync, asked or not, with what
                        // its branch had then.
                        const p = (try self.patch(arena, f.id)).patch.?;
                        const done: Merged = .{
                            .by = m.by,
                            .revision = p.merged_revision orelse want,
                            .base = p.base.?,
                            .found = true,
                            .closes = m.closed,
                        };
                        if (options.dry_run) return self.planned(arena, before.id, done);
                        return self.finish(arena, f.id, spec, options, done);
                    },
                };
                const issue = try self.patch(arena, before.id);
                const base = issue.patch.?.base orelse return error.NoSuchBase;
                // Another base came with the sync: ask for that one.
                if (!std.mem.eql(u8, base, asked.patch.?.base orelse "")) continue;
                if (options.dry_run) if (try self.wouldFollow(arena, issue, base)) |o| return o;
                const base_ref = try patches_mod.branchRef(arena, base);
                const tip = (try self.theirTip(arena, base)) orelse return error.NoSuchBase;
                const by = switch (try self.build(arena, issue, want, tip, spec)) {
                    .commit => |oid| oid,
                    .outcome => |o| return o,
                };
                // What the patch needs there: its revisions, images, the
                // milestone it names.
                const own = [_][]const u8{ issue.id, issue.milestone_id orelse issue.id };
                if (!options.dry_run) _ = try sync.push(arena, remote, .{
                    .fetch = false,
                    .progress = spec.progress,
                    .only = &own,
                });
                const closed = self.closedCommit(arena, issue, want, by, spec, options) catch |e|
                    switch (e) {
                        error.VersionMismatch => continue,
                        else => |x| return x,
                    };
                const done: Merged = .{ .by = by, .revision = want, .base = base };
                if (options.dry_run) return self.planned(arena, before.id, done);
                const key = try self.remoteKey(arena);
                const record = try sync_mod.recordRef(arena, key, .pushed, .issues, issue.id);
                const there = (try self.b().resolveRef(record)) orelse
                    return error.PatchQuarantined;
                if (!there.eql(issue.tip)) return error.PatchQuarantined;
                if (comptime !contract.hasLeasedPush(B)) return error.LeasedPushUnsupported;
                const ref = try repo_mod.refNameOf(arena, issue.id);
                const pushed = try self.b().pushLeased(arena, remote, &.{
                    .{ .src = try by.hexAlloc(arena), .dst = base_ref, .expect = tip },
                    .{ .src = try closed.hexAlloc(arena), .dst = ref, .expect = there },
                });
                if (pushed.rejected()) continue;
                self.b().updateRefs(&.{.{
                    .name = ref,
                    .op = .{ .update = .{ .new = closed, .old = issue.tip } },
                }}) catch |e| switch (e) {
                    // Someone wrote here meanwhile: a sync merges the two.
                    error.RefConflict => {},
                    else => |x| return x,
                };
                return self.finish(arena, issue.id, spec, options, done);
            }
            return error.PushRoundsExhausted;
        }

        /// What a dry run says when the sync of a real one would have
        /// recorded a new revision, or closed the patch as merged.
        fn wouldFollow(
            self: Self,
            arena: Allocator,
            issue: Issue,
            base: []const u8,
        ) Error!?Outcome {
            if (issue.deleted or self.repo.isDone(issue)) return null;
            const key = try self.remoteKey(arena);
            const found = self.patches().look(arena, key, issue) catch |e| switch (e) {
                // A sync passes over those too.
                error.NothingToMerge, error.UnrelatedHistories, error.NoSuchCommit => return null,
                else => |x| return x,
            };
            const news = found orelse return null;
            if (news.merged) |m| return try self.planned(arena, issue.id, .{
                .by = m.by,
                .revision = m.revision,
                .base = base,
                .found = true,
            });
            return if (news.revision) |r| .{ .superseded = r.head } else null;
        }

        /// What a dry run says: with the issues the merge would close.
        fn planned(self: Self, arena: Allocator, id: []const u8, done: Merged) Error!Outcome {
            var out = done;
            const issue = try self.patch(arena, id);
            const projected = try self.project(arena);
            if (out.closes.len == 0)
                out.closes = try patches_mod.closing(arena, &projected, &issue.patch.?);
            return .{ .merged = out };
        }

        fn mergeHere(
            self: Self,
            arena: Allocator,
            id: []const u8,
            want: Oid,
            spec: Spec,
            options: repo_mod.WriteOptions,
        ) Error!Outcome {
            if (try self.patches().commitAt(arena, want) == null) return error.NoSuchCommit;
            for (0..max_rounds) |_| {
                const issue = try self.patch(arena, id);
                const base = issue.patch.?.base orelse return error.NoSuchBase;
                const base_ref = try patches_mod.branchRef(arena, base);
                const tip = (try self.b().commitOf(arena, base_ref)) orelse
                    return error.NoSuchBase;
                var done: Merged = .{ .by = want, .revision = want, .base = base };
                const p = &issue.patch.?;
                const open = !self.repo.isDone(issue) and !issue.deleted;
                // `build` says what is wrong with another revision, and with
                // one that was merged before: opened again, its merge was
                // reverted, say.
                const closable = open and (p.latest() orelse
                    return error.NoSuchRevision).head.eql(want) and
                    !(if (p.merged_revision) |m| m.eql(want) else false);
                if (closable and try self.b().isAncestor(want, tip)) {
                    done.by = (try self.patches().mergedBy(arena, want, tip)).commit;
                    done.found = true;
                } else {
                    done.by = switch (try self.build(arena, issue, want, tip, spec)) {
                        .commit => |oid| oid,
                        .outcome => |o| return o,
                    };
                    // The guards, before the branch moves.
                    _ = try self.closedCommit(arena, issue, want, done.by, spec, .{
                        .author_id = options.author_id,
                        .diagnostics = options.diagnostics,
                        .dry_run = true,
                    });
                    if (options.dry_run) return self.planned(arena, id, done);
                    switch (try self.b().fastForward(arena, base_ref, done.by)) {
                        .moved, .current => {},
                        .in_use => return error.BaseInUse,
                        .absent, .diverged => continue,
                    }
                }
                if (options.dry_run) return self.planned(arena, id, done);
                var edit = try P.mergedEdit(arena, want, done.by);
                edit.author = spec.author;
                _ = try self.repo.update(arena, id, .{ .edit = edit }, options);
                return self.finish(arena, id, spec, options, done);
            }
            return error.ConcurrentModification;
        }

        /// The patch closed as merged, a commit no ref has yet.
        fn closedCommit(
            self: Self,
            arena: Allocator,
            issue: Issue,
            revision: Oid,
            by: Oid,
            spec: Spec,
            options: repo_mod.WriteOptions,
        ) Error!Oid {
            var me = self.repo;
            me.call.detached = true;
            var edit = try P.mergedEdit(arena, revision, by);
            edit.author = spec.author;
            edit.expect = issue.tip;
            return (try me.update(arena, issue.id, .{ .edit = edit }, options)).tip;
        }

        /// What follows a merge: nothing here undoes it.
        fn finish(
            self: Self,
            arena: Allocator,
            id: []const u8,
            spec: Spec,
            options: repo_mod.WriteOptions,
            merged: Merged,
        ) Error!Outcome {
            var out = merged;
            self.follow(arena, id, spec, options, &out) catch |e| {
                if (e == error.OutOfMemory or std.mem.eql(u8, @errorName(e), "Canceled")) return e;
                out.trouble = e;
            };
            return .{ .merged = out };
        }

        fn follow(
            self: Self,
            arena: Allocator,
            id: []const u8,
            spec: Spec,
            options: repo_mod.WriteOptions,
            out: *Merged,
        ) Error!void {
            const base_ref = try patches_mod.branchRef(arena, out.base);
            if (self.remote != null) out.local =
                try self.b().fastForward(arena, base_ref, out.by);
            if (out.closes.len == 0) out.closes = try P.init(
                self.repo.withOptions(options),
                self.remote,
            ).closeIssues(arena, id, out.by);
            if (self.remote) |remote| {
                var ids: std.ArrayList([]const u8) = .empty;
                try ids.append(arena, id);
                for (out.closes) |c| if (c.result == .closed) try ids.append(arena, c.id);
                _ = try S.fromRepo(self.repo).push(arena, remote, .{
                    .progress = spec.progress,
                    .only = ids.items,
                });
            }
            if (spec.delete_head) try self.deleteHead(arena, id, out);
        }

        fn deleteHead(self: Self, arena: Allocator, id: []const u8, out: *Merged) Error!void {
            const head = (try self.patch(arena, id)).patch.?.head orelse return;
            const name = patches_mod.branchName(head) orelse return;
            const ref = try patches_mod.branchRef(arena, name);
            if (try self.isNeeded(arena, id, name)) {
                out.head_branch = .{
                    .name = name,
                    .remote = if (self.remote != null) .needed else null,
                    .here = .needed,
                };
                return;
            }
            const there: ?contract.DeleteBranch = if (self.remote) |remote| blk: {
                if (comptime !contract.hasLeasedPush(B)) return error.LeasedPushUnsupported;
                const tip = (try self.theirTip(arena, name)) orelse break :blk .absent;
                if (!tip.eql(out.revision)) break :blk .moved;
                const r = try self.b().pushLeased(arena, remote, &.{
                    .{ .src = null, .dst = ref, .expect = tip },
                });
                break :blk if (r.rejected()) .moved else .deleted;
            } else null;
            out.head_branch = .{
                .name = name,
                .remote = there,
                .here = try self.b().deleteBranch(arena, ref, out.revision),
            };
        }

        /// Whether another open patch comes from that branch or goes into
        /// it.
        fn isNeeded(self: Self, arena: Allocator, id: []const u8, name: []const u8) Error!bool {
            for (try self.repo.loadForGuards(arena)) |*i| {
                const p = &(i.patch orelse continue);
                if (i.deleted or self.repo.isDone(i.*) or std.mem.eql(u8, i.id, id)) continue;
                for ([_]?[]const u8{ p.base, p.head }) |branch| {
                    const other = patches_mod.branchName(branch orelse continue) orelse continue;
                    if (std.mem.eql(u8, other, name)) return true;
                }
            }
            return false;
        }

        // ─── The commits ───────────────────────────────────────────────

        const Built = union(enum) { commit: Oid, outcome: Outcome };

        /// What the base branch at `tip` becomes, or why it doesn't. Writes
        /// commits, moves no ref.
        fn build(
            self: Self,
            arena: Allocator,
            issue: Issue,
            want: Oid,
            tip: Oid,
            spec: Spec,
        ) Error!Built {
            const why = try self.obstacles(arena, issue.id, tip, spec);
            // Said before what the new revision lacks, its approvals say.
            const done = why.len > 0 and why[0] == .done;
            if (issue.patch.?.latest()) |now| if (!done and !now.head.eql(want))
                return .{ .outcome = .{ .superseded = now.head } };
            if (why.len > 0) return .{ .outcome = .{ .refused = why } };
            if (try self.patches().commitAt(arena, want) == null) return error.NoSuchCommit;
            if (try self.b().isAncestor(want, tip)) return error.NothingToMerge;
            const clean = try self.b().isAncestor(tip, want);
            // git merges those too when told to, but not by accident.
            if (!clean and (try self.b().mergeBases(arena, tip, want)).len == 0)
                return error.UnrelatedHistories;
            return switch (spec.strategy) {
                .ff_only => if (clean) .{ .commit = want } else error.NotFastForward,
                .merge, .squash => self.combine(arena, issue, want, tip, clean, spec),
                .rebase => self.rebase(arena, want, tip, spec),
            };
        }

        fn obstacles(
            self: Self,
            arena: Allocator,
            id: []const u8,
            tip: Oid,
            spec: Spec,
        ) Error![]const patch_model.Obstacle {
            const projected = try self.project(arena);
            const at = projected.find(id) orelse return error.IssueDisappeared;
            const rules = try self.rulesAt(arena, tip, spec.rules);
            const all = try projected.patchObstacles(arena, at, rules);
            if (!spec.force) return all;
            var out: std.ArrayList(patch_model.Obstacle) = .empty;
            for (all) |o| if (!o.canForce()) try out.append(arena, o);
            return out.items;
        }

        /// `tip`: what the base branch is; null when it isn't here.
        fn rulesAt(
            self: Self,
            arena: Allocator,
            tip: ?Oid,
            from: RulesFrom,
        ) Error!patch_model.Rules {
            const otherwise = switch (from) {
                .exactly => |r| return r,
                .base_or => |r| r,
            };
            const code: code_mod.Code(B) = .init(arena, self.b());
            const found = code.file(tip orelse return otherwise, repo_config.file_name) catch |e|
                switch (e) {
                    error.CorruptCode => return error.NoSuchBase,
                    else => |x| return x,
                };
            const file = found orelse return otherwise;
            const there = (try repo_config.parse(arena, file.data)).patches;
            return if (there.required_approvals != null) there.rules() else otherwise;
        }

        fn project(self: Self, arena: Allocator) Error!projection_mod.Projection {
            return projection_mod.build(arena, try self.repo.loadForGuards(arena), .{
                .max_depth = self.repo.limits.max_depth,
                .done_states = self.repo.doneStates(),
            });
        }

        fn combine(
            self: Self,
            arena: Allocator,
            issue: Issue,
            head: Oid,
            tip: Oid,
            clean: bool,
            spec: Spec,
        ) Error!Built {
            const base = (try self.patches().commitAt(arena, tip)) orelse return error.NoSuchBase;
            const tree = if (clean)
                (try self.patches().commitAt(arena, head)).?.tree
            else switch (try self.b().mergeCommits(arena, .{ .ours = tip, .theirs = head })) {
                .tree => |t| t,
                .conflicts => |paths| return .{ .outcome = .{ .conflicts = paths } },
            };
            const squash = spec.strategy == .squash;
            if (squash and tree.eql(base.tree)) return error.NothingToMerge;
            var who = try self.repo.identity(arena, spec.author);
            const default = try defaultMessage(arena, issue, spec.strategy);
            var message = spec.message orelse default;
            if (std.mem.trim(u8, message, " \t\r\n").len == 0) message = default;
            message = std.mem.trimEnd(u8, message, " \t\r\n");
            message = try std.mem.concat(arena, u8, &.{ message, "\n" });
            if (squash) {
                const authors = try self.authorsOf(arena, head, tip);
                for (authors, 0..) |a, i| if (i == 0) {
                    who.author.name = a.name;
                    who.author.email = a.email;
                } else {
                    const value = try std.fmt.allocPrint(arena, "{s} <{s}>", .{ a.name, a.email });
                    message = (try trailers.append(arena, message, "Co-authored-by", value)) orelse
                        message;
                };
            }
            const commit: object.Commit = .{
                .tree = tree,
                .parents = if (squash) &.{tip} else &.{ tip, head },
                .author = who.author,
                .committer = who.committer,
                .message = message,
            };
            const data = try commit.serializeAlloc(arena);
            return .{ .commit = try self.b().writeObject(.commit, data) };
        }

        fn defaultMessage(arena: Allocator, issue: Issue, strategy: Strategy) ![]const u8 {
            if (strategy != .squash) return std.fmt.allocPrint(
                arena,
                "Merge patch {s}: {s}",
                .{ issue.id[0..7], issue.title },
            );
            if (issue.description.len == 0) return issue.title;
            return std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ issue.title, issue.description });
        }

        /// Who wrote the patch's commits, each once, the first one's first.
        fn authorsOf(self: Self, arena: Allocator, head: Oid, tip: Oid) Error![]object.Signature {
            var out: std.ArrayList(object.Signature) = .empty;
            const all = try self.b().revList(arena, tip, head, max_commits);
            next: for (all) |oid| {
                const c = (try self.patches().commitAt(arena, oid)) orelse continue;
                if (c.parents.len > 1) continue;
                for (out.items) |a|
                    if (std.ascii.eqlIgnoreCase(a.email, c.author.email)) continue :next;
                try out.append(arena, c.author);
            }
            return out.items;
        }

        fn rebase(self: Self, arena: Allocator, head: Oid, tip: Oid, spec: Spec) Error!Built {
            const all = try self.b().revList(arena, tip, head, max_commits + 1);
            if (all.len > max_commits) return error.TooManyCommits;
            const who = try self.repo.identity(arena, spec.author);
            var at = tip;
            var tree = ((try self.patches().commitAt(arena, tip)) orelse
                return error.NoSuchBase).tree;
            for (all) |oid| {
                const o = (try self.b().readObject(arena, oid)) orelse return error.NoSuchCommit;
                const c: RawCommit = try .parse(self.b().objectFormat(), o.data);
                if (c.merge) continue;
                const parent = c.parent orelse return error.UnrelatedHistories;
                if (parent.eql(at)) {
                    at = oid;
                    tree = c.tree;
                    continue;
                }
                const next = switch (try self.b().mergeCommits(arena, .{
                    .ours = at,
                    .theirs = oid,
                    .base = parent,
                })) {
                    .tree => |t| t,
                    .conflicts => |paths| return .{ .outcome = .{ .conflicts = paths } },
                };
                // The base has its change already. One that was empty from
                // the start stays, as `git rebase` keeps it.
                if (next.eql(tree)) {
                    const was = (try self.b().readObject(arena, parent)) orelse
                        return error.NoSuchCommit;
                    const before: RawCommit = try .parse(self.b().objectFormat(), was.data);
                    if (!before.tree.eql(c.tree)) continue;
                }
                const data = try c.onto(arena, next, at, who.committer);
                at = try self.b().writeObject(.commit, data);
                tree = next;
            }
            return if (at.eql(tip)) error.NothingToMerge else .{ .commit = at };
        }

        // ─── Helpers ───────────────────────────────────────────────────

        fn patch(self: Self, arena: Allocator, id: []const u8) Error!Issue {
            const issue = (try self.repo.find(arena, id)) orelse return error.IssueDisappeared;
            return if (issue.patch == null) error.NotAPatch else issue;
        }

        fn remoteKey(self: Self, arena: Allocator) Allocator.Error![]const u8 {
            const r = self.remote.?;
            return if (contract.isValidRemoteName(r)) r else sync_mod.remoteKey(arena, r);
        }

        /// The branch on the remote, as the last fetch found it.
        fn theirTip(self: Self, arena: Allocator, branch: []const u8) Error!?Oid {
            const key = try self.remoteKey(arena);
            const ref = (try patches_mod.seenBranchRef(arena, key, branch)) orelse return null;
            return self.b().resolveRef(ref);
        }
    };
}

/// A commit of the code as its bytes: people's commits have names, zones
/// and encodings `object.Commit` doesn't read, and a rebase keeps them.
const RawCommit = struct {
    tree: Oid,
    /// The first.
    parent: ?Oid,
    merge: bool,
    author: []const u8,
    encoding: ?[]const u8,
    message: []const u8,

    fn parse(format: object.ObjectFormat, data: []const u8) error{NoSuchCommit}!RawCommit {
        const end = std.mem.find(u8, data, "\n\n") orelse return error.NoSuchCommit;
        var tree: ?Oid = null;
        var out: RawCommit = .{
            .tree = undefined,
            .parent = null,
            .merge = false,
            .author = "",
            .encoding = null,
            .message = data[end + 2 ..],
        };
        var lines = std.mem.splitScalar(u8, data[0..end], '\n');
        while (lines.next()) |line| {
            const sp = std.mem.findScalar(u8, line, ' ') orelse continue;
            const key = line[0..sp];
            const value = line[sp + 1 ..];
            if (std.mem.eql(u8, key, "tree")) {
                tree = Oid.parseHex(format, value) catch return error.NoSuchCommit;
            } else if (std.mem.eql(u8, key, "parent")) {
                if (out.parent != null) out.merge = true else out.parent =
                    Oid.parseHex(format, value) catch return error.NoSuchCommit;
            } else if (std.mem.eql(u8, key, "author")) {
                out.author = value;
            } else if (std.mem.eql(u8, key, "encoding")) {
                out.encoding = value;
            }
        }
        out.tree = tree orelse return error.NoSuchCommit;
        return if (out.author.len == 0) error.NoSuchCommit else out;
    }

    /// The same commit elsewhere. Its signature goes: it was over the old
    /// one.
    fn onto(
        c: RawCommit,
        arena: Allocator,
        tree: Oid,
        parent: Oid,
        committer: object.Signature,
    ) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(
            arena,
            "tree {f}\nparent {f}\nauthor {s}\ncommitter {f}\n{s}{s}{s}\n{s}",
            .{
                tree,
                parent,
                c.author,
                committer,
                if (c.encoding != null) "encoding " else "",
                c.encoding orelse "",
                if (c.encoding != null) "\n" else "",
                c.message,
            },
        );
    }
};

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const T = @import("test_repo.zig");
const Merge = PatchMerge(GitSim);

/// Alice's patch over a base bob has moved on, on the hub.
const Setup = struct {
    hub: T.Hub,
    id: []const u8 = "",
    bug: []const u8 = "",
    fix: Oid = undefined,
    more: Oid = undefined,
    main: Oid = undefined,

    const files = [_][2][]const u8{ .{ "a", "1\n" }, .{ "b", "1\n" }, .{ "c", "1\n" } };

    fn init(arena: Allocator) !Setup {
        var s: Setup = .{ .hub = .init(arena) };
        const a = try s.hub.on(0);
        const repo = a.sync.repo;
        const base = try T.codeWith(repo, arena, &.{}, "base\n", &files);
        s.fix = try T.codeWith(repo, arena, &.{base}, "fix a\n", &.{
            .{ "a", "2\n" }, files[1], files[2],
        });
        // Someone else's, with headers a rebase keeps or drops.
        const o = (try a.sim.readObject(arena, s.fix)).?;
        const tree = try T.codeWith(repo, arena, &.{}, "x\n", &.{
            .{ "a", "2\n" }, .{ "b", "2\n" }, files[2],
        });
        const t = (try a.patches.commitAt(arena, tree)).?.tree;
        const c = try object.Commit.parse(arena, .sha1, o.data);
        s.more = try a.sim.writeObject(.commit, try std.fmt.allocPrint(
            arena,
            "tree {f}\nparent {f}\nauthor Bob B <bob@b.x> 1700000000 +0100\ncommitter {f}\n" ++
                "encoding ISO-8859-1\ngpgsig x\n y\n\nfix b\n",
            .{ t, s.fix, c.committer },
        ));
        s.main = try T.codeWith(repo, arena, &.{base}, "docs\n", &.{
            files[0], files[1], .{ "c", "2\n" },
        });
        try a.set("refs/heads/main", base);
        try a.set("refs/heads/fix", s.more);
        try a.publish("main", base);
        try a.publish("fix", s.more);
        s.bug = (try repo.create(arena, .{ .title = "Bug" }, .{})).id;
        var spec = (try a.patches.propose(arena, "main", "fix")).spec();
        spec.closes = &.{s.bug};
        s.id = (try repo.create(arena, .{
            .title = "Fix it",
            .body = "Both of them.",
            .patch = spec,
        }, .{})).id;
        try a.publish("main", s.main);
        try a.done();
        return s;
    }

    fn there(s: *Setup, ref: []const u8) !?Oid {
        const hub = try s.hub.on(2);
        return hub.sim.resolveRef(ref);
    }
};

fn commitOf(c: T.Hub.Clone, oid: Oid) !object.Commit {
    return (try c.patches.commitAt(c.arena, oid)).?;
}

test "merge: on the remote's base, with the closed patch, then here" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Setup = try .init(arena);
    const a = try s.hub.on(0);
    const m: Merge = .init(a.sync.repo, "origin");

    // Checked only.
    const dry = try m.merge(arena, s.id, .{}, .{ .dry_run = true });
    try testing.expect(!dry.merged.found);
    try testing.expect((try s.there("refs/heads/main")).?.eql(s.main));
    try testing.expect(try s.there("refs/issues/x") == null);

    const seen = try m.preview(arena, s.id, .default);
    try testing.expect(seen.obstacles.len == 0 and !seen.contained);
    try testing.expectEqual(@as(usize, 0), seen.conflicts.?.len);
    try testing.expect(seen.closes[0].result == .closed);

    const got = (try m.merge(arena, s.id, .{ .delete_head = true }, .{})).merged;
    try testing.expect(got.trouble == null and !got.found);
    const c = try commitOf(a, got.by);
    try testing.expect(c.parents[0].eql(s.main) and c.parents[1].eql(s.more));
    const subject = try std.fmt.allocPrint(arena, "Merge patch {s}: Fix it\n", .{s.id[0..7]});
    try testing.expectEqualStrings(subject, c.message);
    try testing.expectEqual(contract.FastForward.moved, got.local.?);
    try testing.expect((try a.sim.resolveRef("refs/heads/main")).?.eql(got.by));
    try testing.expectEqual(contract.DeleteBranch.deleted, got.head_branch.?.remote.?);
    try testing.expectEqual(contract.DeleteBranch.deleted, got.head_branch.?.here);
    try testing.expect(got.closes[0].result == .closed);
    const issue = try a.patch(s.id);
    try testing.expect(patch_model.isMerged(&issue));
    try testing.expect(issue.patch.?.merged_revision.?.eql(s.more));
    try testing.expectEqualStrings(try got.by.hexAlloc(arena), issue.field("Fixed-By").?);
    try testing.expect((try a.patch(s.bug)).state == .closed);
    try a.done();

    // All of it is on the hub, and bob has it with a sync.
    try testing.expect((try s.there("refs/heads/main")).?.eql(got.by));
    try testing.expect(try s.there("refs/heads/fix") == null);
    try testing.expect((try s.there(try repo_mod.refNameOf(arena, s.id))).?.eql(issue.tip));
    const b = try s.hub.on(1);
    _ = try b.sync.merge(arena, "origin", .{});
    try testing.expect((try b.patch(s.bug)).state == .closed);
    try testing.expect(patch_model.isMerged(&(try b.patch(s.id))));

    const again = try m.merge(arena, s.id, .{}, .{});
    try testing.expect(again.refused[0] == .done);
}

test "merge: into the base it has on the remote, though no sync asked for it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Setup = try .init(arena);
    const a = try s.hub.on(0);
    _ = try a.sync.sync(arena, "origin", .{});
    try a.publish("v1", s.main);
    try a.done();
    // Bob takes it to another branch, and alice doesn't know.
    const b = try s.hub.on(1);
    _ = try b.sync.sync(arena, "origin", .{});
    _ = try b.sync.repo.edit(arena, s.id, .{ .patch = .{ .base = "v1" } }, .{});
    _ = try b.sync.sync(arena, "origin", .{});
    try b.done();

    const again = try s.hub.on(0);
    const m: Merge = .init(again.sync.repo, "origin");
    const got = (try m.merge(arena, s.id, .{}, .{})).merged;
    try testing.expectEqualStrings("v1", got.base);
    try testing.expect((try s.there("refs/heads/v1")).?.eql(got.by));
    try testing.expect((try s.there("refs/heads/main")).?.eql(s.main));
}

test "merge: squash, rebase and ff-only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]Strategy{ .squash, .rebase, .ff_only }) |strategy| {
        try testing.expectEqual(strategy, Strategy.parse(strategy.text()).?);
        var s: Setup = try .init(arena);
        const a = try s.hub.on(0);
        const m: Merge = .init(a.sync.repo, "origin");
        if (strategy == .ff_only) {
            const spec: Spec = .{ .strategy = strategy };
            try testing.expectError(error.NotFastForward, m.merge(arena, s.id, spec, .{}));
            try a.publish("main", (try commitOf(a, s.fix)).parents[0]);
            const got = (try m.merge(arena, s.id, spec, .{})).merged;
            try testing.expect(got.by.eql(s.more));
            try testing.expect((try s.there("refs/heads/main")).?.eql(s.more));
            continue;
        }
        const got = (try m.merge(arena, s.id, .{ .strategy = strategy }, .{})).merged;
        try testing.expect(got.trouble == null);
        const c = try commitOf(a, got.by);
        const merged = try a.sim.mergeCommits(arena, .{ .ours = s.main, .theirs = s.more });
        try testing.expect(c.tree.eql(merged.tree));
        try testing.expectEqual(@as(usize, 1), c.parents.len);
        const first = try commitOf(a, s.fix);
        if (strategy == .squash) {
            try testing.expect(c.parents[0].eql(s.main));
            try testing.expectEqualStrings(first.author.email, c.author.email);
            try testing.expectEqualStrings(
                "Fix it\n\nBoth of them.\n\nCo-authored-by: Bob B <bob@b.x>\n",
                c.message,
            );
        } else {
            try testing.expectEqualStrings("fix b\n", c.message);
            try testing.expectEqualStrings("Bob B", c.author.name);
            const raw = (try a.sim.readObject(arena, got.by)).?.data;
            try testing.expect(std.mem.find(u8, raw, "\nencoding ISO-8859-1\n\nfix b\n") != null);
            try testing.expect(std.mem.find(u8, raw, "gpgsig") == null);
            const below = try commitOf(a, c.parents[0]);
            try testing.expectEqualStrings("fix a\n", below.message);
            try testing.expect(below.parents[0].eql(s.main));
        }
    }
}

test "merge: a base that moves before the push is merged onto again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Setup = try .init(arena);
    const a = try s.hub.on(0);
    // Someone pushes right after the fetch, twice.
    const Rival = struct {
        clone: T.Hub.Clone,
        at: Oid,
        left: u32 = 2,

        fn phase(context: *anyopaque, p: sync_mod.Phase) void {
            const r: *@This() = @ptrCast(@alignCast(context));
            if (p != .pushing or r.left == 0) return;
            r.left -= 1;
            r.at = T.codeWith(r.clone.sync.repo, r.clone.arena, &.{r.at}, "meanwhile\n", &.{
                Setup.files[0], Setup.files[1], .{ "c", "2\n" },
            }) catch unreachable;
            r.clone.publish("main", r.at) catch unreachable;
        }
    };
    var rival: Rival = .{ .clone = a, .at = s.main };
    const got = (try Merge.init(a.sync.repo, "origin").merge(arena, s.id, .{
        .progress = .{ .context = &rival, .phase = Rival.phase },
    }, .{})).merged;
    try testing.expectEqual(@as(u32, 0), rival.left);
    try testing.expect(got.trouble == null);
    try testing.expect((try commitOf(a, got.by)).parents[0].eql(rival.at));
    try testing.expect((try s.there("refs/heads/main")).?.eql(got.by));
    const issue = try a.patch(s.id);
    try testing.expectEqualStrings(try got.by.hexAlloc(arena), issue.field("Fixed-By").?);
    try testing.expect((try s.there(try repo_mod.refNameOf(arena, s.id))).?.eql(issue.tip));
}

test "merge: what stops it changes nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Setup = try .init(arena);
    const a = try s.hub.on(0);
    const repo = a.sync.repo;
    const m: Merge = .init(repo, "origin");
    const rules: RulesFrom = .{ .base_or = .{ .required_approvals = 1 } };

    // Rules, and what force does about them.
    const why = (try m.merge(arena, s.id, .{ .rules = rules }, .{})).refused;
    try testing.expectEqual(@as(usize, 1), why.len);
    try testing.expectEqual(@as(u32, 1), why[0].approvals.need);
    _ = try repo.edit(arena, s.id, .{ .patch = .{ .draft = true } }, .{});
    const forced = (try m.merge(arena, s.id, .{ .rules = rules, .force = true }, .{})).refused;
    try testing.expectEqual(@as(usize, 1), forced.len);
    try testing.expect(forced[0] == .draft);
    _ = try repo.edit(arena, s.id, .{ .patch = .{ .draft = false } }, .{});

    // Files changed on both sides.
    const rival = try T.codeWith(repo, arena, &.{s.main}, "rival\n", &.{
        Setup.files[0], .{ "b", "9\n" }, .{ "c", "2\n" },
    });
    try a.publish("main", rival);
    for ([_]Strategy{ .merge, .squash, .rebase }) |strategy| {
        const paths = (try m.merge(arena, s.id, .{ .strategy = strategy }, .{})).conflicts;
        try testing.expectEqual(@as(usize, 1), paths.len);
        try testing.expectEqualStrings("b", paths[0]);
    }
    try testing.expectEqualStrings("b", (try m.preview(arena, s.id, .default)).conflicts.?[0]);
    try testing.expect((try s.there("refs/heads/main")).?.eql(rival));

    // Commits pushed since it was looked at.
    try a.publish("main", s.main);
    const newer = try T.codeWith(repo, arena, &.{s.more}, "sneaky\n", &.{
        .{ "a", "3\n" }, .{ "b", "2\n" }, Setup.files[2],
    });
    try a.publish("fix", newer);
    _ = try a.sync.merge(arena, "origin", .{ .follow = false });
    try testing.expect((try m.merge(arena, s.id, .{}, .{})).superseded.eql(newer));
    try testing.expect((try s.there("refs/heads/main")).?.eql(s.main));
    try testing.expect((try a.patch(s.id)).state == .open);
    const got = (try m.merge(arena, s.id, .{ .rules = rules, .force = true }, .{})).merged;
    try testing.expect(got.revision.eql(newer));

    const bug = try repo.create(arena, .{ .title = "Bug" }, .{});
    try testing.expectError(error.NotAPatch, m.merge(arena, bug.id, .{}, .{}));
}

test "merge: merged on the remote already, and without a remote" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Setup = try .init(arena);
    var a = try s.hub.on(0);
    const by = try T.code(a.sync.repo, arena, &.{ s.main, s.more }, "by hand\n");
    try a.publish("main", by);
    const found = (try Merge.init(a.sync.repo, "origin").merge(arena, s.id, .{}, .{})).merged;
    try testing.expect(found.found and found.by.eql(by) and found.trouble == null);
    try testing.expect(found.closes[0].result == .closed);
    try testing.expect(patch_model.isMerged(&(try a.patch(s.id))));

    s = try .init(arena);
    a = try s.hub.on(0);
    const m: Merge = .init(a.sync.repo, null);
    const dry = (try m.merge(arena, s.id, .{}, .{ .dry_run = true })).merged;
    try testing.expect(!(try a.sim.resolveRef("refs/heads/main")).?.eql(dry.by));
    const got = (try m.merge(arena, s.id, .{ .delete_head = true }, .{})).merged;
    try testing.expect((try a.sim.resolveRef("refs/heads/main")).?.eql(got.by));
    try testing.expect(got.local == null and got.head_branch.?.remote == null);
    try testing.expect(try a.sim.resolveRef("refs/heads/fix") == null);
    try testing.expect(patch_model.isMerged(&(try a.patch(s.id))));
    try testing.expect((try s.there("refs/heads/main")).?.eql(s.main));

    // Merged here by hand.
    s = try .init(arena);
    a = try s.hub.on(0);
    const hand = try T.code(a.sync.repo, arena, &.{ s.main, s.more }, "by hand\n");
    try a.set("refs/heads/main", hand);
    const mine = (try Merge.init(a.sync.repo, null).merge(arena, s.id, .{}, .{})).merged;
    try testing.expect(mine.found and mine.by.eql(hand));
    // Opened again after a revert: merging that revision does nothing.
    _ = try a.sync.repo.setState(arena, s.id, .{ .state = .open }, .{});
    const here: Merge = .init(a.sync.repo, null);
    try testing.expectError(error.NothingToMerge, here.merge(arena, s.id, .{}, .{}));

    // Merged by hand, but it has newer commits: it isn't merged.
    s = try .init(arena);
    a = try s.hub.on(0);
    try a.set("refs/heads/main", try T.code(a.sync.repo, arena, &.{ s.main, s.more }, "by hand\n"));
    const newer = try T.code(a.sync.repo, arena, &.{s.more}, "more\n");
    _ = try a.patches.update(arena, s.id, .{ .commit = newer }, .{});
    const old = try Merge.init(a.sync.repo, null).merge(arena, s.id, .{ .revision = s.more }, .{});
    try testing.expect(old.superseded.eql(newer));
    try testing.expect((try a.patch(s.id)).state == .open);
}

test "merge: a dry run writes nothing of its own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Setup = try .init(arena);
    const a = try s.hub.on(0);
    const m: Merge = .init(a.sync.repo, "origin");
    _ = try a.sync.sync(arena, "origin", .{});
    const was = try a.patch(s.id);

    // Commits it doesn't know yet, then those merged.
    const newer = try T.code(a.sync.repo, arena, &.{s.more}, "more\n");
    try a.publish("fix", newer);
    const new = try m.merge(arena, s.id, .{}, .{ .dry_run = true });
    try testing.expect(new.superseded.eql(newer));
    const by = try T.code(a.sync.repo, arena, &.{ s.main, newer }, "by hand\n");
    try a.publish("main", by);
    const found = (try m.merge(arena, s.id, .{}, .{ .dry_run = true })).merged;
    try testing.expect(found.found and found.by.eql(by) and found.revision.eql(newer));
    try testing.expect(found.closes[0].result == .closed);

    try testing.expect((try a.patch(s.id)).tip.eql(was.tip));
    try testing.expect((try a.patch(s.bug)).state == .open);
    // What it said.
    const got = (try m.merge(arena, s.id, .{}, .{})).merged;
    try testing.expect(got.found and got.by.eql(by) and got.revision.eql(newer));
    try testing.expect((try a.patch(s.bug)).state == .closed);
}

test "merge: a patch can't loosen the rules on its base" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s: Setup = try .init(arena);
    const a = try s.hub.on(0);
    const strict = "[patches]\n\trequiredApprovals = 1\n";
    const main = try T.codeWith(a.sync.repo, arena, &.{s.main}, "rules\n", &.{
        .{ repo_config.file_name, strict }, Setup.files[0], Setup.files[1], .{ "c", "2\n" },
    });
    try a.publish("main", main);
    try a.set("refs/heads/main", main);
    // None, as the patch that is checked out has it.
    const loose: RulesFrom = .{ .base_or = .{} };
    for ([_]?[]const u8{ "origin", null }) |remote| {
        const m: Merge = .init(a.sync.repo, remote);
        const why = (try m.merge(arena, s.id, .{ .rules = loose }, .{})).refused;
        try testing.expectEqual(@as(u32, 1), why[0].approvals.need);
        const seen = try m.preview(arena, s.id, loose);
        try testing.expectEqual(@as(u32, 1), seen.obstacles[0].approvals.need);
        // A host's own rules stand.
        const own = try m.preview(arena, s.id, .{ .exactly = .{} });
        try testing.expectEqual(@as(usize, 0), own.obstacles.len);
    }
}

test "merge: a branch another open patch needs stays" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_]?[]const u8{ "origin", null }) |remote| {
        var s: Setup = try .init(arena);
        const a = try s.hub.on(0);
        const top = try T.codeWith(a.sync.repo, arena, &.{s.more}, "on top\n", &.{
            .{ "a", "2\n" }, .{ "b", "2\n" }, Setup.files[2], .{ "d", "1\n" },
        });
        try a.set("refs/heads/top", top);
        const on_top = try a.sync.repo.create(arena, .{
            .title = "On top",
            .patch = (try a.patches.propose(arena, "fix", "top")).spec(),
        }, .{});
        const m: Merge = .init(a.sync.repo, remote);
        const head = (try m.merge(arena, s.id, .{ .delete_head = true }, .{})).merged.head_branch.?;
        try testing.expectEqual(contract.DeleteBranch.needed, head.here);
        try testing.expectEqual(remote == null, head.remote == null);
        try testing.expect((try a.sim.resolveRef("refs/heads/fix")).?.eql(s.more));
        try testing.expect((try s.there("refs/heads/fix")).?.eql(s.more));
        // Nothing needs its own.
        _ = try a.sync.repo.edit(arena, on_top.id, .{ .patch = .{ .base = "main" } }, .{});
        const last = (try m.merge(arena, on_top.id, .{ .delete_head = true }, .{})).merged;
        try testing.expectEqual(contract.DeleteBranch.deleted, last.head_branch.?.here);
    }
}
