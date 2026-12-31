//! A patch (format.md §12): an issue that proposes a change. `issue.zig`
//! reads it from the commit DAG with everything else; here is what it
//! reads into, and what follows from it: which approvals count, which
//! change requests stand, how comments make threads.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("../backend/object.zig");
const fields_fmt = @import("../format/fields.zig");
const review_fmt = @import("../format/review.zig");
const core_fmt = @import("../format/core.zig");
const issue_model = @import("issue.zig");
const Oid = object.Oid;
const Signature = object.Signature;
const Issue = issue_model.Issue;

/// One version of the proposed commits.
pub const Revision = struct {
    /// The commit proposed: its identity, so two clones recording the same
    /// head make one revision.
    head: Oid,
    /// The merge base with the base branch when it was recorded last. Null
    /// when missing or invalid.
    base: ?Oid,
    /// The issue commit that recorded it first, and who did.
    recorded_in: Oid,
    author: Signature,
};

/// Where a comment is in the patch's files.
pub const Anchor = struct {
    revision: Oid,
    path: []const u8,
    side: review_fmt.Side = .new,
    /// Null: the comment is on the file.
    lines: ?review_fmt.Lines = null,
    /// `review.anchorOf` those lines, to find them in another revision.
    /// Null when missing or invalid: they are only shown in their own.
    hash: ?review_fmt.Sha256 = null,
};

/// A verdict on one revision. Its summary is the comment's text.
pub const Review = struct {
    /// Its commit, a comment of the issue.
    commit: Oid,
    author: Signature,
    verdict: review_fmt.Verdict,
    revision: Oid,
};

pub const Patch = struct {
    /// Who opened it. Their own approval doesn't count.
    author: Signature,
    /// `X-Base`: the branch it is to be merged into.
    base: ?[]const u8 = null,
    /// `X-Head`: the branch it comes from, for people. The revisions name
    /// the commits.
    head: ?[]const u8 = null,
    draft: bool = false,
    /// In the order they were recorded first.
    revisions: []const Revision = &.{},
    /// The newest one, an index into `revisions`: the one a review is
    /// about and a merge takes. Not always the last: a branch may go back
    /// to an earlier head, and concurrent ones resolve as fields do.
    current: ?usize = null,
    /// Issues that merging closes.
    closes: []const []const u8 = &.{},
    /// Whose review is asked for.
    reviewers: []const fields_fmt.Assignee = &.{},
    /// Every review, oldest first.
    reviews: []const Review = &.{},
    /// Each reviewer's latest one that isn't just a comment, by email.
    standing: []const Review = &.{},
    /// `X-Merged-Revision`: what was merged.
    merged_revision: ?Oid = null,

    pub fn latest(p: *const Patch) ?Revision {
        return p.revisions[p.current orelse return null];
    }

    /// Which revision `head` is, counted from 1 as people name them.
    pub fn numberOf(p: *const Patch, head: Oid) ?u32 {
        for (p.revisions, 1..) |r, n| if (r.head.eql(head)) return @intCast(n);
        return null;
    }

    pub fn revision(p: *const Patch, head: Oid) ?Revision {
        for (p.revisions) |r| if (r.head.eql(head)) return r;
        return null;
    }

    /// Whether `r` counts as an approval now: standing, on the current
    /// revision, and not the author's own.
    pub fn isApproval(p: *const Patch, r: Review) bool {
        const now = p.latest() orelse return false;
        return r.verdict == .approve and r.revision.eql(now.head) and
            !std.ascii.eqlIgnoreCase(r.author.email, p.author.email);
    }

    pub fn approvals(p: *const Patch, arena: Allocator) Allocator.Error![]const Review {
        var out: std.ArrayList(Review) = .empty;
        for (p.standing) |r| if (p.isApproval(r)) try out.append(arena, r);
        return out.items;
    }

    /// The change requests that stand, on whatever revision: a new
    /// revision doesn't clear one, only its reviewer does.
    pub fn changeRequests(p: *const Patch, arena: Allocator) Allocator.Error![]const Review {
        var out: std.ArrayList(Review) = .empty;
        for (p.standing) |r| if (r.verdict == .request_changes) try out.append(arena, r);
        return out.items;
    }
};

/// What the repository asks of a patch before it is merged. Advisory:
/// `patch merge` keeps to them unless forced, a plain `git push` doesn't.
pub const Rules = struct {
    required_approvals: u32 = 0,
};

/// A reason not to merge now.
pub const Obstacle = union(enum) {
    /// Deleted, merged or closed.
    done,
    draft,
    no_revision,
    approvals: struct { have: u32, need: u32 },
    /// A change request that stands.
    changes_requested: Review,
    /// An issue or patch it waits for that isn't done.
    blocked_by: []const u8,

    /// Whether a merge may go ahead anyway when told to.
    pub fn canForce(o: Obstacle) bool {
        return switch (o) {
            .done, .draft, .no_revision => false,
            .approvals, .changes_requested, .blocked_by => true,
        };
    }

    /// In a few words, for a person: "1 of 2 approvals".
    pub fn format(o: Obstacle, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (o) {
            .done => try w.writeAll("it is closed"),
            .draft => try w.writeAll("it is a draft"),
            .no_revision => try w.writeAll("it has no commits"),
            .approvals => |a| try w.print("it has {d} of {d} approvals", .{ a.have, a.need }),
            .changes_requested => |r| try w.print("{s} requested changes", .{r.author.name}),
            .blocked_by => |id| try w.print("it waits for {s}", .{id[0..@min(id.len, 7)]}),
        }
    }
};

/// `Reason` of a merged patch.
pub const merged_reason = "merged";

pub fn isMerged(issue: *const Issue) bool {
    return issue.kind == .patch and issue.state.isDone(&.{}) and
        std.mem.eql(u8, issue.field("Reason") orelse "", merged_reason);
}

/// A comment and its replies.
pub const Thread = struct {
    /// Indexes into `Issue.comments`.
    root: usize,
    /// Oldest first, replies to replies included.
    replies: []const usize,
    resolved: bool,
};

/// The comments that are no reply, each with its replies, in the order of
/// `Issue.comments`. Commits that only changed fields are left out.
pub fn threads(arena: Allocator, issue: *const Issue) Allocator.Error![]const Thread {
    const all = issue.comments;
    var index: std.AutoHashMapUnmanaged([Oid.max_byte_len]u8, usize) = .empty;
    for (all, 0..) |c, i| try index.put(arena, c.oid.bytes, i);
    const replies = try arena.alloc(std.ArrayList(usize), all.len);
    for (replies) |*r| r.* = .empty;
    // The thread each comment is in, once known: no chain is walked twice.
    const root_of = try arena.alloc(?usize, all.len);
    @memset(root_of, null);
    var chain: std.ArrayList(usize) = .empty;
    for (all, 0..) |c, i| {
        if (c.kind != .comment or c.reply_to == null) continue;
        chain.clearRetainingCapacity();
        var at = i;
        // A commit can't name one that doesn't exist yet, so replies never
        // loop.
        const root = while (true) {
            if (root_of[at]) |known| break known;
            const up = all[at].reply_to orelse break at;
            try chain.append(arena, at);
            at = index.get(up.bytes) orelse break at;
        };
        for (chain.items) |x| root_of[x] = root;
        try replies[root].append(arena, i);
    }
    var out: std.ArrayList(Thread) = .empty;
    for (all, replies, 0..) |c, r, i| {
        // An update someone replied to starts a thread too.
        if (c.reply_to != null or (c.kind != .comment and r.items.len == 0)) continue;
        try out.append(arena, .{ .root = i, .replies = r.items, .resolved = c.resolved });
    }
    return out.items;
}

/// The comment that starts the thread `comment` is in: itself, unless it
/// answers another.
pub fn threadRoot(issue: *const Issue, comment: Oid) Oid {
    var at = comment;
    // Replies never loop; the count only bounds the walk.
    for (0..issue.comments.len) |_| {
        const up = for (issue.comments) |c| {
            if (c.oid.eql(at)) break c.reply_to;
        } else null;
        at = up orelse return at;
    }
    return at;
}
