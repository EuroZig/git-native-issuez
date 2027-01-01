//! A review not submitted yet (format.md §12): comments on a patch kept in
//! `refs/issuez-drafts/<uuid>`, in this clone only. The ref is a commit
//! whose parents are the drafts, in the order they were written. Each is a
//! commit without parents that has the message the comment will have, so a
//! draft keeps its ID while others come and go. Submitting writes them all
//! and the verdict at once.

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("../backend/contract.zig");
const object = @import("../backend/object.zig");
const review_fmt = @import("../format/review.zig");
const trailers = @import("../format/trailers.zig");
const issue_model = @import("../model/issue.zig");
const patch_model = @import("../model/patch.zig");
const pins_mod = @import("pins.zig");
const purge = @import("purge.zig");
const repo_mod = @import("repo.zig");

const Oid = object.Oid;
const Comment = issue_model.Comment;

/// What one patch may have.
pub const max_drafts = 1000;

pub fn Drafts(comptime B: type) type {
    const R = repo_mod.Repo(B);
    return struct {
        const Self = @This();

        repo: R,

        pub const Error = R.Error || error{
            /// `max_drafts` reached.
            TooManyDrafts,
            /// No draft of that ID, or none at all.
            DraftNotFound,
        };

        pub fn init(repo: R) Self {
            return .{ .repo = repo };
        }

        /// The patch's drafts as the comments they'd be, oldest first, each
        /// `oid` the draft's ID.
        pub fn list(self: Self, arena: Allocator, id: []const u8) Error![]const Comment {
            const read_as = try self.preview(arena, id);
            const out = try arena.alloc(Comment, read_as.drafts.len);
            for (read_as.drafts, out) |oid, *d| {
                d.* = for (read_as.issue.comments) |c| {
                    if (c.oid.eql(oid)) break c;
                } else return error.CorruptIssue;
            }
            return out;
        }

        pub const Preview = struct {
            /// The patch as if the drafts were its newest comments. Its tip
            /// is no version of the patch then.
            issue: issue_model.Issue,
            /// Those that are drafts.
            drafts: []const Oid,
        };

        /// The patch with the drafts in their threads, for whoever writes
        /// them.
        pub fn preview(self: Self, arena: Allocator, id: []const u8) Error!Preview {
            const issue = try self.patch(arena, id);
            const ref = try pins_mod.draftRefName(arena, issue.id);
            const oids = (try self.read(arena, ref)).oids;
            if (oids.len == 0) return .{ .issue = issue, .drafts = &.{} };
            var commits: std.ArrayList(issue_model.CommitInput) = .empty;
            try commits.appendSlice(arena, try self.repo.loadCommits(arena, issue.tip));
            var at = issue.tip;
            for (oids) |oid| {
                const c = try self.commit(arena, oid);
                try commits.append(arena, .{
                    .oid = oid,
                    .parents = try arena.dupe(Oid, &.{at}),
                    .author = c.author,
                    .committer = c.committer,
                    .message = c.message,
                });
                at = oid;
            }
            return .{
                .issue = try issue_model.materialize(arena, issue.id, at, commits.items),
                .drafts = oids,
            };
        }

        pub const Draft = struct {
            text: []const u8,
            reply_to: ?Oid = null,
            anchor: ?patch_model.Anchor = null,
        };

        /// Its ID. A draft that says the same in the same place is that one.
        pub fn add(self: Self, arena: Allocator, id: []const u8, draft: Draft) Error!Oid {
            return self.change(arena, id, null, draft);
        }

        /// A new text for a draft, in its place; its ID changes with it.
        pub fn edit(
            self: Self,
            arena: Allocator,
            id: []const u8,
            draft: Oid,
            text: []const u8,
        ) Error!Oid {
            const now = for (try self.list(arena, id)) |c| {
                if (c.oid.eql(draft)) break c;
            } else return error.DraftNotFound;
            return self.change(arena, id, draft, .{
                .text = text,
                .reply_to = now.reply_to,
                .anchor = now.anchor,
            });
        }

        fn change(
            self: Self,
            arena: Allocator,
            id: []const u8,
            replaces: ?Oid,
            draft: Draft,
        ) Error!Oid {
            const issue = try self.patch(arena, id);
            const spec: repo_mod.EditSpec = .{
                .comment = draft.text,
                .about = .{ .reply_to = draft.reply_to, .anchor = draft.anchor },
            };
            try spec.about.check(issue);
            // What can't be sent from here is said now, not on submit.
            try self.repo.checkPolicyOf(arena, issue.id, .{ .edit = spec });
            const message = try self.repo.commentMessage(arena, spec);
            const ref = try pins_mod.draftRefName(arena, issue.id);
            for (0..self.repo.limits.cas_retries) |_| {
                const now = try self.read(arena, ref);
                const same: ?Oid = for (now.oids) |oid| {
                    if (std.mem.eql(u8, (try self.commit(arena, oid)).message, message)) break oid;
                } else null;
                if (same) |oid| if (replaces == null or replaces.?.eql(oid)) return oid;
                const oid = same orelse try self.writeLoose(arena, &.{}, message);
                var next: std.ArrayList(Oid) = .empty;
                var found = false;
                for (now.oids) |o| {
                    const here = if (replaces) |r| r.eql(o) else false;
                    if (here) found = true;
                    if (!here) try next.append(arena, o) else if (same == null)
                        try next.append(arena, oid);
                }
                if (replaces == null) try next.append(arena, oid) else if (!found)
                    return error.DraftNotFound;
                if (next.items.len > max_drafts) return error.TooManyDrafts;
                if (try self.write(arena, ref, now.tip, next.items)) return oid;
            }
            return error.ConcurrentModification;
        }

        /// Drops a draft, or all of them (null).
        pub fn remove(self: Self, arena: Allocator, id: []const u8, draft: ?Oid) Error!void {
            const issue = try self.patch(arena, id);
            const ref = try pins_mod.draftRefName(arena, issue.id);
            for (0..self.repo.limits.cas_retries) |_| {
                const now = try self.read(arena, ref);
                var next: std.ArrayList(Oid) = .empty;
                if (draft) |d| for (now.oids) |oid| {
                    if (!oid.eql(d)) try next.append(arena, oid);
                };
                if (now.oids.len == 0 or next.items.len == now.oids.len)
                    return error.DraftNotFound;
                if (try self.write(arena, ref, now.tip, next.items)) return;
            }
            return error.ConcurrentModification;
        }

        pub const Submit = struct {
            verdict: review_fmt.Verdict,
            /// The revision it judges; null: the current one.
            revision: ?Oid = null,
            /// The summary. A verdict needs none, and neither does a plain
            /// `comment` with drafts: those are all it says then.
            text: ?[]const u8 = null,
            /// Comments that are no drafts, after those: an embedder's that
            /// keeps its users' pending reviews itself.
            comments: []const Draft = &.{},
            /// False leaves the drafts as they are.
            drafts: bool = true,
            author: ?object.Signature = null,
            expect: ?Oid = null,
        };

        /// The patch's drafts as its comments, then the review, all of it
        /// or nothing; the drafts are gone after. Works without drafts too.
        pub fn submit(
            self: Self,
            arena: Allocator,
            id: []const u8,
            spec: Submit,
            options: repo_mod.WriteOptions,
        ) Error!repo_mod.Receipt {
            var me = self.repo.withOptions(options);
            var retries: u32 = 0;
            me.call.retries = &retries;
            const issue = try self.patch(arena, id);
            const says = spec.text != null and
                std.mem.trim(u8, spec.text.?, " \t\r\n").len > 0;
            const reviews = says or spec.verdict != .comment;
            const judged = spec.revision orelse
                (issue.patch.?.latest() orelse return error.NoSuchRevision).head;
            const review: repo_mod.EditSpec = .{
                .comment = spec.text,
                .about = .{ .review = .{ .verdict = spec.verdict, .revision = judged } },
            };
            try me.checkPolicyOf(arena, issue.id, .{ .edit = review });
            if (spec.comments.len > max_drafts) return error.TooManyDrafts;
            const comments = try arena.alloc([]const u8, spec.comments.len);
            const abouts = try arena.alloc(repo_mod.About, 1 + spec.comments.len);
            abouts[0] = review.about;
            for (spec.comments, comments, abouts[1..]) |c, *m, *about| {
                about.* = .{ .reply_to = c.reply_to, .anchor = c.anchor };
                const edit_spec: repo_mod.EditSpec = .{ .comment = c.text, .about = about.* };
                try me.checkPolicyOf(arena, issue.id, .{ .edit = edit_spec });
                m.* = try me.commentMessage(arena, edit_spec);
            }
            const tip = try me.appendSeries(arena, issue.id, spec.author, spec.expect, Submitted{
                .drafts = self,
                .ref = if (spec.drafts) try pins_mod.draftRefName(arena, issue.id) else null,
                .comments = comments,
                .abouts = abouts,
                .review = if (reviews) try me.commentMessage(arena, review) else null,
            });
            return .{
                .tip = tip,
                .wrote = true,
                .retries = retries,
                .kind = if (reviews) .review else .comment,
            };
        }

        const Submitted = struct {
            drafts: Self,
            /// Null: not the drafts.
            ref: ?[]const u8,
            comments: []const []const u8,
            abouts: []const repo_mod.About,
            review: ?[]const u8,

            pub fn series(
                s: Submitted,
                arena: Allocator,
                current: issue_model.Issue,
            ) R.Error!R.Series {
                for (s.abouts) |about| try about.check(current);
                const now: Now = if (s.ref) |ref|
                    try s.drafts.read(arena, ref)
                else
                    .{ .tip = null, .oids = &.{} };
                var out: std.ArrayList([]const u8) = .empty;
                for (now.oids) |oid| {
                    const message = (try s.drafts.commit(arena, oid)).message;
                    try out.append(arena, try s.drafts.answering(arena, current, message));
                }
                try out.appendSlice(arena, s.comments);
                if (s.review) |text| try out.append(arena, text);
                if (out.items.len == 0) return error.EmptyText;
                const tip = now.tip orelse return .{ .messages = out.items };
                return .{
                    .messages = out.items,
                    .ops = try arena.dupe(contract.RefUpdate, &.{
                        .{ .name = s.ref.?, .op = .{ .delete = tip } },
                    }),
                };
            }
        };

        /// A draft's message with the ID its `X-Reply-To` has now: a purge
        /// gives the comments after it, and the one purged, another.
        fn answering(
            self: Self,
            arena: Allocator,
            current: issue_model.Issue,
            message: []const u8,
        ) R.Error![]const u8 {
            const format = self.repo.backend.objectFormat();
            const key = "X-Reply-To";
            const block = try trailers.parse(arena, message, .{});
            const was = trailers.lastValue(block, key) orelse return message;
            const to = Oid.parseHex(format, was) catch return message;
            for (current.comments) |c| if (c.oid.eql(to)) return message;
            const commits = try self.repo.loadCommits(arena, current.tip);
            const history = try purge.indexOf(arena, commits);
            for (commits) |c| {
                const said = try trailers.parse(arena, c.message, .{});
                const first = purge.firstId(format, c.oid, said, &history);
                if (c.oid.eql(first) or !first.eql(try self.firstOf(arena, to))) continue;
                const line = try std.fmt.allocPrint(arena, "\n{s}: {s}", .{ key, was });
                const at = std.mem.findLast(u8, message, line) orelse break;
                return std.fmt.allocPrint(arena, "{s}\n{s}: {f}{s}", .{
                    message[0..at], key, c.oid, message[at + line.len ..],
                });
            }
            return self.repo.refuse(error.CommentNotFound, key, was, null);
        }

        /// The ID a comment had before any purge, when it is still here.
        fn firstOf(self: Self, arena: Allocator, oid: Oid) R.Error!Oid {
            const c = self.commit(arena, oid) catch |e| switch (e) {
                error.CorruptIssue => return oid,
                else => |x| return x,
            };
            const block = try trailers.parse(arena, c.message, .{});
            return purge.firstId(self.repo.backend.objectFormat(), oid, block, &.empty);
        }

        fn patch(self: Self, arena: Allocator, id: []const u8) R.Error!issue_model.Issue {
            const issue = (try self.repo.find(arena, id)) orelse return error.IssueDisappeared;
            return if (issue.patch == null) error.NotAPatch else issue;
        }

        const Now = struct { tip: ?Oid, oids: []const Oid };

        fn read(self: Self, arena: Allocator, ref: []const u8) R.Error!Now {
            const tip = (try self.repo.backend.resolveRef(ref)) orelse
                return .{ .tip = null, .oids = &.{} };
            return .{ .tip = tip, .oids = (try self.commit(arena, tip)).parents };
        }

        fn commit(self: Self, arena: Allocator, oid: Oid) R.Error!object.Commit {
            const b = self.repo.backend;
            const o = (try b.readObject(arena, oid)) orelse return error.CorruptIssue;
            if (o.kind != .commit) return error.CorruptIssue;
            return object.Commit.parse(arena, b.objectFormat(), o.data) catch |e| switch (e) {
                error.OutOfMemory => error.OutOfMemory,
                error.InvalidCommit => error.CorruptIssue,
            };
        }

        /// False when someone else changed the drafts meanwhile.
        fn write(
            self: Self,
            arena: Allocator,
            ref: []const u8,
            old: ?Oid,
            oids: []const Oid,
        ) R.Error!bool {
            const op: contract.RefUpdate.Op = if (oids.len == 0)
                .{ .delete = old.? }
            else
                repo_mod.moveOp(old, try self.writeLoose(arena, oids, "Review drafts\n"));
            self.repo.backend.updateRefs(&.{.{ .name = ref, .op = op }}) catch |e| switch (e) {
                error.RefConflict => return false,
                else => |x| return x,
            };
            return true;
        }

        fn writeLoose(
            self: Self,
            arena: Allocator,
            parents: []const Oid,
            message: []const u8,
        ) R.Error!Oid {
            var me = self.repo;
            // Said on submit, about the comment.
            me.call.local_only = false;
            return me.writeCommit(arena, parents, try me.identity(arena, null), message);
        }
    };
}

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const RacingSim = @import("racing_sim.zig").RacingSim;
const T = @import("test_repo.zig");

test "drafts: kept here, with IDs that last, submitted at once" {
    var fx: T.TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(77);
    const head = try T.code(repo, arena, &.{}, "head\n");
    const p = try repo.create(arena, .{
        .title = "Fix",
        .patch = .{ .base = "main", .revision = .{ .head = head, .base = head } },
    }, .{});
    const asked = try repo.comment(arena, p.id, .{ .text = "Why?" }, .{});
    const drafts: Drafts(GitSim) = .init(repo);
    try testing.expectEqual(@as(usize, 0), (try drafts.list(arena, p.id)).len);
    try testing.expectError(error.DraftNotFound, drafts.remove(arena, p.id, null));

    const anchor: patch_model.Anchor = .{
        .revision = head,
        .path = "src/a.zig",
        .lines = .{ .first = 3, .last = 4 },
        .hash = .of("teh\n"),
    };
    const one = try drafts.add(arena, p.id, .{ .text = "Typo", .anchor = anchor });
    const two = try drafts.add(arena, p.id, .{
        .text = "Because\n\nof this",
        .reply_to = asked.tip,
    });
    const three = try drafts.add(arena, p.id, .{ .text = "Never mind" });
    try testing.expect((try drafts.add(arena, p.id, .{ .text = "Never mind" })).eql(three));
    // Elsewhere it is another one.
    var other_place = anchor;
    other_place.lines = .{ .first = 9, .last = 9 };
    const four = try drafts.add(arena, p.id, .{ .text = "Typo", .anchor = other_place });
    try testing.expect(!four.eql(one));

    try drafts.remove(arena, p.id, three);
    const fixed = try drafts.edit(arena, p.id, one, "Typo: teh");
    try testing.expectError(error.DraftNotFound, drafts.edit(arena, p.id, one, "Again"));
    var got = try drafts.list(arena, p.id);
    try testing.expectEqual(@as(usize, 3), got.len);
    for ([_]Oid{ fixed, two, four }, got) |oid, c| try testing.expect(c.oid.eql(oid));
    try testing.expectEqualStrings("Typo: teh", try got[0].currentText(arena));
    try testing.expectEqualDeep(@as(?patch_model.Anchor, anchor), got[0].anchor);
    try testing.expect(got[1].reply_to.?.eql(asked.tip));
    try testing.expectEqualStrings("Because\n\nof this", try got[1].currentText(arena));
    // An edit that says what another draft does there leaves one.
    const moved = try drafts.add(arena, p.id, .{ .text = "Typo: teh", .anchor = other_place });
    try testing.expect((try drafts.edit(arena, p.id, four, "Typo: teh")).eql(moved));
    got = try drafts.list(arena, p.id);
    try testing.expectEqual(@as(usize, 3), got.len);
    try testing.expect(got[2].oid.eql(moved));

    try testing.expectError(error.CommentNotFound, drafts.add(arena, p.id, .{
        .text = "x",
        .reply_to = head,
    }));
    try testing.expectError(error.EmptyText, drafts.add(arena, p.id, .{ .text = " \n" }));
    // None of it is on the patch.
    var issue = (try repo.find(arena, p.id)).?;
    try testing.expectEqual(@as(usize, 1), issue.comments.len);

    // Submitted against an old tip, and checked only: nothing.
    try testing.expectError(error.VersionMismatch, drafts.submit(arena, p.id, .{
        .verdict = .approve,
        .expect = p.tip,
    }, .{}));
    try testing.expectError(error.NoSuchRevision, drafts.submit(arena, p.id, .{
        .verdict = .approve,
        .revision = asked.tip,
    }, .{}));
    _ = try drafts.submit(arena, p.id, .{ .verdict = .approve }, .{ .dry_run = true });
    try testing.expectEqual(@as(usize, 3), (try drafts.list(arena, p.id)).len);

    const r = try drafts.submit(arena, p.id, .{
        .verdict = .request_changes,
        .text = "Some typos",
    }, .{});
    try testing.expectEqual(repo_mod.Receipt.Kind.review, r.kind);
    issue = (try repo.find(arena, p.id)).?;
    try testing.expect(issue.tip.eql(r.tip));
    try testing.expectEqual(@as(usize, 5), issue.comments.len);
    try testing.expectEqualDeep(@as(?patch_model.Anchor, anchor), issue.comments[1].anchor);
    try testing.expect(issue.comments[2].reply_to.?.eql(asked.tip));
    try testing.expectEqualStrings("Some typos", issue.comments[4].subject);
    const review = issue.patch.?.reviews[0];
    try testing.expect(review.commit.eql(r.tip) and review.revision.eql(head));
    const ref = try pins_mod.draftRefName(arena, p.id);
    try testing.expect(try sim.resolveRef(ref) == null);

    // Drafts alone, no verdict; then nothing to say at all.
    _ = try drafts.add(arena, p.id, .{ .text = "One more" });
    const plain = try drafts.submit(arena, p.id, .{ .verdict = .comment }, .{});
    try testing.expectEqual(repo_mod.Receipt.Kind.comment, plain.kind);
    issue = (try repo.find(arena, p.id)).?;
    try testing.expectEqual(@as(usize, 1), issue.patch.?.reviews.len);
    try testing.expectError(
        error.EmptyText,
        drafts.submit(arena, p.id, .{ .verdict = .comment }, .{}),
    );

    // Comments given with it go after the drafts, or without them.
    _ = try drafts.add(arena, p.id, .{ .text = "Kept" });
    const given: []const Drafts(GitSim).Draft = &.{
        .{ .text = "Here", .anchor = anchor },
        .{ .text = "And there", .reply_to = asked.tip },
    };
    _ = try drafts.submit(arena, p.id, .{
        .verdict = .approve,
        .comments = given,
        .drafts = false,
    }, .{});
    try testing.expectEqual(@as(usize, 1), (try drafts.list(arena, p.id)).len);
    _ = try drafts.submit(arena, p.id, .{ .verdict = .comment, .comments = given }, .{});
    issue = (try repo.find(arena, p.id)).?;
    const last = issue.comments[issue.comments.len - 6 ..];
    for ([_][]const u8{ "Here", "And there", "Approve", "Kept", "Here", "And there" }, last) |t, c|
        try testing.expectEqualStrings(t, c.subject);
    try testing.expectEqualDeep(@as(?patch_model.Anchor, anchor), last[4].anchor);
    try testing.expectError(error.CommentNotFound, drafts.submit(arena, p.id, .{
        .verdict = .approve,
        .comments = &.{.{ .text = "x", .reply_to = head }},
    }, .{}));

    const bug = try repo.create(arena, .{ .title = "Bug" }, .{});
    try testing.expectError(error.NotAPatch, drafts.add(arena, bug.id, .{ .text = "x" }));
}

test "submit: an answer finds the comment a purge gave another ID" {
    var fx: T.TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(78);
    const head = try T.code(repo, arena, &.{}, "head\n");
    const p = try repo.create(arena, .{
        .title = "Fix",
        .patch = .{ .base = "main", .revision = .{ .head = head, .base = head } },
    }, .{});
    const secret = try repo.comment(arena, p.id, .{ .text = "My password" }, .{});
    const asked = try repo.comment(arena, p.id, .{ .text = "Why?" }, .{});
    const drafts: Drafts(GitSim) = .init(repo);
    const text = "Because\n\nX-Reply-To: is no trailer here\n\nof this";
    for ([_]Oid{ asked.tip, secret.tip }) |to|
        _ = try drafts.add(arena, p.id, .{ .text = text, .reply_to = to });
    const purger: purge.Purge(GitSim) = .fromRepo(repo);
    _ = try purger.comment(arena, p.id, secret.tip, .{}, .{});

    _ = try drafts.submit(arena, p.id, .{ .verdict = .comment }, .{});
    const issue = (try repo.find(arena, p.id)).?;
    try testing.expectEqual(@as(usize, 4), issue.comments.len);
    try testing.expect(!issue.comments[1].oid.eql(asked.tip));
    try testing.expect(issue.comments[2].reply_to.?.eql(issue.comments[1].oid));
    try testing.expect(issue.comments[3].reply_to.?.eql(issue.comments[0].oid));
    try testing.expectEqualStrings(text, try issue.comments[2].currentText(arena));
}

test "submit: a comment meanwhile is kept, before the review" {
    var fx: T.TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const calm = try fx.open(5);
    const head = try T.code(calm, arena, &.{}, "head\n");
    const p = try calm.create(arena, .{
        .title = "Fix",
        .patch = .{ .base = "main", .revision = .{ .head = head, .base = head } },
    }, .{});
    _ = try Drafts(GitSim).init(calm).add(arena, p.id, .{ .text = "Mine" });
    var racing: RacingSim = .{
        .sim = sim,
        .race = .{ .ref = try repo_mod.refNameOf(arena, p.id), .message = "Theirs" },
    };
    const drafts: Drafts(RacingSim) = .init(.init(&racing));
    const r = try drafts.submit(arena, p.id, .{ .verdict = .approve }, .{});
    try testing.expectEqual(@as(u32, 1), r.retries);
    const issue = (try calm.find(arena, p.id)).?;
    try testing.expectEqual(@as(usize, 3), issue.comments.len);
    for ([_][]const u8{ "Theirs", "Mine", "Approve" }, issue.comments) |text, c|
        try testing.expectEqualStrings(text, c.subject);
}
