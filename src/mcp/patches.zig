//! What the tools say of patches, and how they take it: the fields follow
//! `git issue patch --json` (docs/json.md, "Patch"). The diff is text, a
//! tenth of its JSON, with the line numbers comments go by.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const tools = @import("tools.zig");

const model = issuez.model.patch;
const review_fmt = issuez.format.review;
const diff_mod = issuez.backend.diff;
const Oid = issuez.engine.Oid;
const Person = tools.Person;
const text = tools.text;
const oidText = tools.oidText;
const optionalText = tools.optionalText;

pub const Revision = struct {
    /// From 1, in the order they were recorded.
    number: u32,
    /// The commit proposed.
    commit: []const u8,
    /// Its merge base with the base branch then.
    base: ?[]const u8 = null,
    /// Who recorded it, whoever synced first: the commit says who wrote it.
    author: Person,
    date: []const u8,
};

/// What an issue has when it is a patch.
pub const Patch = struct {
    /// The branch it is to be merged into.
    base: ?[]const u8 = null,
    /// The branch it comes from.
    head: ?[]const u8 = null,
    /// Not ready for review.
    draft: bool,
    merged: bool,
    merged_revision: ?[]const u8 = null,
    /// The number of the revision proposed now, which needn't be the last.
    current: ?u32 = null,
    revisions: []const Revision,
    /// The issues that merging it closes.
    closes: []const []const u8,
    /// Whose review is asked for, by email.
    reviewers: []const []const u8,
    /// The approvals that count: of the current revision, not the author's.
    approved_by: []const []const u8,
    /// The change requests that stand, on whatever revision.
    changes_requested_by: []const []const u8,
};

pub const Obstacle = struct { kind: []const u8, description: []const u8 };

pub const Closing = struct {
    id: []const u8,
    title: []const u8,
    /// closed, done (it is already), missing or refused.
    result: []const u8,
    problem: ?[]const u8 = null,
};

/// What merging it would do, as far as this clone knows.
pub const Merge = struct {
    /// Why not to.
    obstacles: []const Obstacle,
    /// The base branch has the commits already.
    contained: bool,
    /// The files both sides changed; left out when it can't be told here.
    conflicts: ?[]const []const u8 = null,
    closes: []const Closing,
};

/// Lines of a file, `first_line` to `last_line`; the file without them.
pub const Place = struct {
    path: []const u8,
    /// old: the lines are numbered as in the base, for deleted ones.
    side: review_fmt.Side,
    first_line: ?u32 = null,
    last_line: ?u32 = null,
};

pub const Verdict = struct {
    /// approve, request-changes or comment.
    verdict: []const u8,
    /// The commit judged.
    revision: []const u8,
};

pub const ThreadComment = struct {
    id: []const u8,
    author: Person,
    date: []const u8,
    text: []const u8,
    /// Only in this clone, until review_patch submits it.
    draft: bool = false,
    edited: bool = false,
    /// Without its text: only there for the answers to it.
    deleted: bool = false,
    reply_to: ?[]const u8 = null,
    /// A review's.
    review: ?Verdict = null,
};

pub const Thread = struct {
    /// The comment that starts it.
    id: []const u8,
    resolved: bool,
    /// Its lines changed or went since; `made_on` says where they were.
    outdated: bool,
    /// Where it is in the current revision.
    place: ?Place = null,
    /// Where it was written, and on which revision's commit.
    made_on: ?struct { revision: []const u8, place: Place } = null,
    /// The first starts the thread, the rest answer it, oldest first.
    comments: []const ThreadComment,
};

pub const PatchDetail = struct {
    /// With `patch`.
    issue: tools.Issue,
    description: []const u8,
    /// Left out once it is merged or closed.
    merge: ?Merge = null,
    threads: []const Thread,
};

pub const ChangedFile = struct {
    path: []const u8,
    /// Its name before a rename or copy.
    old_path: ?[]const u8 = null,
    status: diff_mod.Status,
    binary: bool = false,
    added: u32,
    deleted: u32,
};

pub const ChangedCommit = struct {
    change: diff_mod.RangeDiff.Change,
    old: ?[]const u8 = null,
    new: ?[]const u8 = null,
    subject: []const u8,
};

pub const PatchDiff = struct {
    id: []const u8,
    /// Its number.
    revision: u32,
    commit: []const u8,
    /// What it is compared with.
    base: []const u8,
    files: []const ChangedFile = &.{},
    /// With `since`: what became of each commit.
    commits: []const ChangedCommit = &.{},
    diff: []const u8,
    /// `limit` was reached: ask for single files with `paths`.
    truncated: bool = false,
};

pub const PatchWritten = struct {
    id: []const u8,
    /// Its tip; unchanged by a draft.
    version: []const u8,
    /// False when nothing had to change.
    wrote: bool,
    /// The number of the current revision, and its commit.
    revision: ?u32 = null,
    commit: ?[]const u8 = null,
    /// The comment written.
    comment_id: ?[]const u8 = null,
};

// Arguments.

const id_description = "The patch's ID, a unique prefix, or a forge ID.";
const revision_description = "A revision: its number or the beginning of its commit's ID. " ++
    "Default: the current one.";

pub const ListArgs = struct {
    state: enum { open, merged, closed, all } = .open,
    review_requested: ?[]const u8 = null,
    base: ?[]const u8 = null,
    limit: u32 = 100,
    repo: ?[]const u8 = null,

    pub const descriptions = .{
        .state = "open (drafts too), merged, closed without being merged, or all.",
        .review_requested = "Only those that wait for a review of this email; me: of the " ++
            "git identity here.",
        .base = "Only those to be merged into this branch.",
        .limit = "At most this many patches, newest first (total counts them all).",
        .repo = tools.repo_description,
    };
};

pub const ShowArgs = struct {
    id: []const u8,
    repo: ?[]const u8 = null,

    pub const descriptions = .{ .id = id_description, .repo = tools.repo_description };
};

pub const DiffArgs = struct {
    id: []const u8,
    revision: ?[]const u8 = null,
    since: ?[]const u8 = null,
    paths: []const []const u8 = &.{},
    stat: bool = false,
    limit: u32 = 3000,
    repo: ?[]const u8 = null,

    pub const descriptions = .{
        .id = id_description,
        .revision = revision_description,
        .since = "Instead of the change, what became of each commit since this revision " ++
            "(git range-diff). Not with paths or stat.",
        .paths = "Only these files or directories, from the top of the repository.",
        .stat = "Only the files and how much of each changed.",
        .limit = "At most this many lines of diff.",
        .repo = tools.repo_description,
    };
};

pub const CreateArgs = struct {
    title: ?[]const u8 = null,
    description: ?[]const u8 = null,
    head: ?[]const u8 = null,
    base: ?[]const u8 = null,
    draft: bool = false,
    closes: []const []const u8 = &.{},
    reviewers: []const []const u8 = &.{},
    labels: []const []const u8 = &.{},
    repo: ?[]const u8 = null,

    pub const descriptions = .{
        .title = "One line. Default: the commit's own, when there is one commit.",
        .description = "Markdown: what it changes and why. Default: that commit's message.",
        .head = "The branch to propose. Default: the one checked out.",
        .base = "The branch to merge it into. Default: .gitissuez's, else the remote's default.",
        .draft = "Not ready for review yet; edit_issue's draft changes it.",
        .closes = "Issues that merging it closes (IDs or unique prefixes).",
        .reviewers = "Emails of those whose review is asked for.",
        .labels = "Labels, without commas.",
        .repo = tools.repo_description,
    };
};

pub const UpdateArgs = struct {
    id: []const u8,
    head: ?[]const u8 = null,
    base: ?[]const u8 = null,
    note: ?[]const u8 = null,
    add_closes: []const []const u8 = &.{},
    remove_closes: []const []const u8 = &.{},
    expect_version: ?[]const u8 = null,
    repo: ?[]const u8 = null,

    pub const descriptions = .{
        .id = id_description,
        .head = "The commits of this branch. Default: of the branch the patch comes from.",
        .base = "Merge it into this branch instead.",
        .note = "What is new, for the reviewers (Markdown).",
        .add_closes = "More issues that merging it closes.",
        .remove_closes = "Issues it no longer closes.",
        .expect_version = tools.expect_description,
        .repo = tools.repo_description,
    };
};

pub const CommentArgs = struct {
    id: []const u8,
    text: []const u8,
    path: ?[]const u8 = null,
    line: ?u32 = null,
    last_line: ?u32 = null,
    side: review_fmt.Side = .new,
    revision: ?[]const u8 = null,
    reply_to: ?[]const u8 = null,
    draft: bool = false,
    repo: ?[]const u8 = null,

    pub const descriptions = .{
        .id = id_description,
        .text = "Markdown.",
        .path = "The file it is about, from the top of the repository. Without one it is " ++
            "about the whole patch.",
        .line = "The line in that file, as patch_diff numbers them. Without one it is about " ++
            "the file.",
        .last_line = "The last one of several lines.",
        .side = "old: line counts as in the base, for deleted lines (patch_diff's left number).",
        .revision = revision_description,
        .reply_to = "Answers this comment (its ID or a unique prefix, see show_patch). Not " ++
            "with path.",
        .draft = "Keep it in this clone until review_patch submits it with the verdict.",
        .repo = tools.repo_description,
    };
};

pub const ResolveArgs = struct {
    id: []const u8,
    comment: []const u8,
    undo: bool = false,
    repo: ?[]const u8 = null,

    pub const descriptions = .{
        .id = "The ID of the patch or issue, a unique prefix, or a forge ID.",
        .comment = "Any comment of the thread (its ID or a unique prefix).",
        .undo = "Open it again.",
        .repo = tools.repo_description,
    };
};

pub const ReviewArgs = struct {
    id: []const u8,
    verdict: enum { approve, request_changes, comment },
    text: ?[]const u8 = null,
    revision: ?[]const u8 = null,
    expect_version: ?[]const u8 = null,
    repo: ?[]const u8 = null,

    pub const descriptions = .{
        .id = id_description,
        .verdict = "request_changes stands in the merge's way until you approve. An approval " ++
            "counts for that revision only, and your own patch's not at all.",
        .text = "The summary (Markdown). comment needs one, unless there are drafts.",
        .revision = revision_description ++ " Give the one you read.",
        .expect_version = tools.expect_description,
        .repo = tools.repo_description,
    };
};

// From the library's.

pub fn patchOf(arena: Allocator, issue: *const issuez.engine.Issue) Allocator.Error!?Patch {
    const p = &(issue.patch orelse return null);
    const revisions = try arena.alloc(Revision, p.revisions.len);
    for (p.revisions, revisions, 1..) |r, *o, n| o.* = .{
        .number = @intCast(n),
        .commit = try oidText(arena, r.head),
        .base = if (r.base) |b| try oidText(arena, b) else null,
        .author = try tools.person(arena, r.author),
        .date = try tools.time(arena, r.author.time, r.author.tz_offset_minutes),
    };
    return .{
        .base = try optionalText(arena, p.base),
        .head = try optionalText(arena, p.head),
        .draft = p.draft,
        .merged = model.isMerged(issue),
        .merged_revision = if (p.merged_revision) |m| try oidText(arena, m) else null,
        .current = if (p.current) |n| @intCast(n + 1) else null,
        .revisions = revisions,
        .closes = try tools.texts(arena, p.closes),
        .reviewers = try tools.emails(arena, p.reviewers),
        .approved_by = try reviewersOf(arena, try p.approvals(arena)),
        .changes_requested_by = try reviewersOf(arena, try p.changeRequests(arena)),
    };
}

fn reviewersOf(
    arena: Allocator,
    reviews: []const model.Review,
) Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, reviews.len);
    for (reviews, out) |r, *o| o.* = try text(arena, r.author.email);
    return out;
}

pub fn mergeOf(arena: Allocator, m: issuez.patch_merge.Preview) Allocator.Error!Merge {
    const obstacles = try arena.alloc(Obstacle, m.obstacles.len);
    for (m.obstacles, obstacles) |x, *o| o.* = .{
        .kind = @tagName(x),
        .description = try text(arena, try std.fmt.allocPrint(arena, "{f}", .{x})),
    };
    const closes = try arena.alloc(Closing, m.closes.len);
    for (m.closes, closes) |c, *o| o.* = .{
        .id = try text(arena, c.id),
        .title = try text(arena, c.title),
        .result = @tagName(c.result),
        .problem = switch (c.result) {
            .refused => |e| issuez.errors.describe(e) orelse @errorName(e),
            else => null,
        },
    };
    return .{
        .obstacles = obstacles,
        .contained = m.contained,
        .conflicts = if (m.conflicts) |c| try tools.texts(arena, c) else null,
        .closes = closes,
    };
}

pub fn threadsOf(
    arena: Allocator,
    read: anytype,
    placed: []const issuez.code.PlacedThread,
) Allocator.Error![]const Thread {
    const issue: *const issuez.engine.Issue = &read.issue;
    var out: std.ArrayList(Thread) = .empty;
    for (placed) |x| {
        if (!x.thread.isLive(issue)) continue;
        const root = issue.comments[x.thread.root];
        var comments: std.ArrayList(ThreadComment) = .empty;
        try comments.append(arena, try commentOf(arena, issue, read.drafts, root));
        for (x.thread.replies) |r| if (!issue.comments[r].deleted)
            try comments.append(arena, try commentOf(arena, issue, read.drafts, issue.comments[r]));
        try out.append(arena, .{
            .id = comments.items[0].id,
            .resolved = x.thread.resolved,
            .outdated = if (x.place) |at| at == .outdated else false,
            .place = if (x.place) |at| switch (at) {
                .at => |a| try placeOf(arena, a.path, a.side, a.lines),
                .outdated => null,
            } else null,
            .made_on = if (root.anchor) |a| .{
                .revision = try oidText(arena, a.revision),
                .place = try placeOf(arena, a.path, a.side, a.lines),
            } else null,
            .comments = comments.items,
        });
    }
    return out.items;
}

fn placeOf(
    arena: Allocator,
    path: []const u8,
    side: review_fmt.Side,
    lines: ?review_fmt.Lines,
) Allocator.Error!Place {
    return .{
        .path = try text(arena, path),
        .side = side,
        .first_line = if (lines) |l| l.first else null,
        .last_line = if (lines) |l| l.last else null,
    };
}

fn commentOf(
    arena: Allocator,
    issue: *const issuez.engine.Issue,
    drafts: []const Oid,
    c: issuez.model.issue.Comment,
) Allocator.Error!ThreadComment {
    return .{
        .id = try oidText(arena, c.oid),
        .author = try tools.person(arena, c.author),
        .date = try tools.time(arena, c.author.time, c.author.tz_offset_minutes),
        // Left out, as `show_issue` leaves out the comment.
        .text = if (c.deleted) "" else try text(arena, try c.currentText(arena)),
        .draft = for (drafts) |d| {
            if (d.eql(c.oid)) break true;
        } else false,
        .edited = c.edited,
        .deleted = c.deleted,
        .reply_to = if (c.reply_to) |r| try oidText(arena, r) else null,
        .review = if (issue.patch) |p| if (p.reviewIn(c.oid)) |r| .{
            .verdict = r.verdict.text(),
            .revision = try oidText(arena, r.revision),
        } else null else null,
    };
}

pub fn filesOf(arena: Allocator, d: diff_mod.Diff) Allocator.Error![]const ChangedFile {
    const out = try arena.alloc(ChangedFile, d.files.len);
    for (d.files, out) |f, *o| o.* = .{
        .path = try text(arena, f.path()),
        .old_path = if (f.status == .renamed or f.status == .copied)
            try text(arena, f.old.?.path)
        else
            null,
        .status = f.status,
        .binary = f.binary,
        .added = f.added,
        .deleted = f.deleted,
    };
    return out;
}

pub const Cut = struct { text: []const u8, truncated: bool };

/// The hunks, each line after its number in the old and the new file:
///
/// ```
/// src/login.zig
/// @@ -1,2 +1,3 @@
///     1     1  pub fn login(user: []const u8) !void {
///           2 +    if (user.len == 0) return error.NoUser;
/// ```
///
/// At most `limit` lines.
pub fn numbered(arena: Allocator, d: diff_mod.Diff, limit: u32) Allocator.Error!Cut {
    var out: std.Io.Writer.Allocating = .init(arena);
    const cut = write(&out.writer, d, limit) catch return error.OutOfMemory;
    return .{ .text = try text(arena, out.written()), .truncated = cut or d.too_long };
}

/// Whether there was more.
fn write(w: *std.Io.Writer, d: diff_mod.Diff, limit: u32) std.Io.Writer.Error!bool {
    var n: u32 = 0;
    for (d.files) |f| {
        if (f.hunks.len == 0) continue;
        if (n >= limit) return true;
        try w.print("{s}\n", .{f.path()});
        for (f.hunks) |h| {
            if (n >= limit) return true;
            try w.print("@@ -{d},{d} +{d},{d} @@{s}{s}\n", .{
                h.old_start,                        h.old_count, h.new_start, h.new_count,
                if (h.section.len > 0) " " else "", h.section,
            });
            for (h.lines) |l| {
                if (n >= limit) return true;
                n += 1;
                if (l.old > 0) try w.print("{d:>5} ", .{l.old}) else try w.writeAll("      ");
                if (l.new > 0) try w.print("{d:>5} ", .{l.new}) else try w.writeAll("      ");
                try w.print("{c}{s}\n", .{ l.kind.sign(), l.text });
                if (l.no_newline) try w.writeAll("            \\ No newline at end of file\n");
            }
        }
    }
    return false;
}

/// The commits of a range diff, and the lines that differ between two
/// versions of one.
pub fn rangeOf(
    arena: Allocator,
    r: diff_mod.RangeDiff,
    limit: u32,
) Allocator.Error!struct { []const ChangedCommit, Cut } {
    const commits = try arena.alloc(ChangedCommit, r.pairs.len);
    var out: std.ArrayList(u8) = .empty;
    var n: u32 = 0;
    var cut = false;
    for (r.pairs, commits) |p, *o| {
        o.* = .{
            .change = p.change,
            .old = if (p.old) |c| try oidText(arena, c.oid) else null,
            .new = if (p.new) |c| try oidText(arena, c.oid) else null,
            .subject = try text(arena, p.subject),
        };
        if (p.diff.len == 0) continue;
        if (n >= limit) {
            cut = true;
            continue;
        }
        try out.print(arena, "{s}\n", .{p.subject});
        for (p.diff) |l| {
            if (n >= limit) {
                cut = true;
                break;
            }
            n += 1;
            try out.print(arena, "    {s}\n", .{l});
        }
    }
    return .{ commits, .{ .text = try text(arena, out.items), .truncated = cut } };
}
