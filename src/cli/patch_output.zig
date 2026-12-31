//! Patches as text, for `git issue patch` and `git issue show`.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("context.zig");
const model = issuez.model.patch;
const Comment = issuez.model.issue.Comment;
const Issue = issuez.engine.Issue;
const Oid = issuez.engine.Oid;
const Writer = std.Io.Writer;

/// What merging it would do, as far as is known here.
pub fn preview(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    id: []const u8,
) !issuez.patch_merge.Preview {
    const remote = issuez.sync.defaultRemote(B, ctx.arena, repo.backend) catch |e| switch (e) {
        error.UnknownIssueRemote => null,
        else => |x| return x,
    };
    const rules: model.Rules = if (ctx.repoConfig()) |c| c.patches.rules() else .{};
    return issuez.PatchMerge(B).init(repo, remote).preview(ctx.arena, id, rules);
}

/// A patch in a list: `1a2b3c4 [draft] Faster ls (fast into main; 1 approval)`.
pub fn line(
    arena: std.mem.Allocator,
    w: *Writer,
    issue: *const Issue,
    done_states: []const []const u8,
) (Writer.Error || std.mem.Allocator.Error)!void {
    const p = &issue.patch.?;
    const status = model.statusOf(issue, done_states);
    try w.print("{s} [{t}] {s} (", .{
        issuez.format.uuid.shortId(issue.id),
        status,
        issue.title,
    });
    if (p.head) |head| try w.print("{s} ", .{head});
    try w.print("into {s}", .{p.base orelse "?"});
    if (status == .open or status == .draft) {
        const approvals = (try p.approvals(arena)).len;
        if (approvals > 0) try w.print("; {d} approval{s}", .{
            approvals,
            if (approvals == 1) "" else "s",
        });
        for (try p.changeRequests(arena), 0..) |r, i| try w.print("{s}{s}", .{
            if (i == 0) "; changes requested by " else ", ",
            r.author.name,
        });
    }
    try w.writeAll(")\n");
}

pub const Summary = struct {
    issue: *const Issue,
    patch: *const model.Patch,
    /// Null for one that is done.
    merge: ?issuez.patch_merge.Preview,
};

/// The header lines a patch has beside an issue's.
pub fn summary(arena: std.mem.Allocator, w: *Writer, s: Summary) Writer.Error!void {
    const p = s.patch;
    if (p.head) |head| try w.print("Merge:   {s} into {s}\n", .{ head, p.base orelse "?" }) else {
        try w.print("Merge:   into {s}\n", .{p.base orelse "?"});
    }
    if (p.latest()) |now| {
        const hex = now.head.hex();
        try w.print("Revision: {d} ({s})", .{ p.current.? + 1, hex.short() });
        if (p.revisions.len > 1) try w.print(" of {d}", .{p.revisions.len});
        try w.writeByte('\n');
    } else try w.writeAll("Revision: none\n");
    if (p.merged_revision) |m| if (model.isMerged(s.issue))
        try w.print("Merged:  {f}\n", .{revision(p, m)});
    for (p.reviewers, 0..) |a, i| try w.print("{s}{s}", .{
        if (i == 0) "Reviewers: " else ", ",
        a.email,
    });
    if (p.reviewers.len > 0) try w.writeByte('\n');
    for (p.standing, 0..) |r, i| try w.print("{s}{s} {s} {f}{s}\n", .{
        if (i == 0) "Reviews: " else "         ",
        r.author.name,
        said(r.verdict),
        revision(p, r.revision),
        if (r.verdict != .approve or p.isApproval(r))
            ""
        else if (std.ascii.eqlIgnoreCase(r.author.email, p.author.email))
            " (their own, it doesn't count)"
        else
            " (there is a newer one, it doesn't count)",
    });
    const m = s.merge orelse return;
    if (m.contained) return w.print(
        "Mergeable: no, {s} has its commits already\n",
        .{p.base orelse "its base"},
    );
    var n: usize = 0;
    for (m.obstacles) |o| {
        try w.print("{s}{f}", .{ if (n == 0) "Mergeable: no, " else "; ", o });
        n += 1;
    }
    const conflicts = m.conflicts orelse {
        return w.writeAll(if (n == 0) "Mergeable: can't be told here\n" else "\n");
    };
    if (conflicts.len > 0) {
        try w.writeAll(if (n == 0) "Mergeable: no, conflicts in " else "; conflicts in ");
        try w.writeAll(std.mem.join(arena, ", ", conflicts) catch "?");
    } else if (n == 0) try w.writeAll("Mergeable: yes");
    try w.writeByte('\n');
}

/// Whether `summary` or the references show this field.
pub fn shows(key: []const u8) bool {
    for ([_][]const u8{
        "X-Kind", "X-Base", "X-Head", "X-Draft", "X-Revision", "X-Merged-Revision",
    }) |k| if (std.mem.eql(u8, key, k)) return true;
    return false;
}

fn said(v: issuez.format.review.Verdict) []const u8 {
    return switch (v) {
        .approve => "approved",
        .request_changes => "requested changes on",
        .comment => "reviewed",
    };
}

/// What a comment is about, a line in brackets each.
pub fn about(w: *Writer, issue: *const Issue, c: Comment) Writer.Error!void {
    if (issue.patch) |*p| {
        if (p.reviewIn(c.oid)) |r| try w.print("  [{s} {f}]\n", .{
            switch (r.verdict) {
                .approve => "Approved",
                .request_changes => "Requested changes on",
                .comment => "Reviewed",
            },
            revision(p, r.revision),
        });
        if (c.anchor) |a| try w.print("  [On {f} in {f}]\n", .{
            where(a.path, a.side, a.lines), revision(p, a.revision),
        });
    }
    if (c.reply_to) |to| {
        const hex = to.hex();
        try w.print("  [Answers {s}]\n", .{hex.short()});
    }
    if (c.resolved) try w.writeAll("  [Resolved]\n");
}

pub fn where(
    path: []const u8,
    side: issuez.format.review.Side,
    lines: ?issuez.format.review.Lines,
) Where {
    return .{ .path = path, .side = side, .lines = lines };
}

/// `src/a.zig:12-14`, as editors take it; the old side says so.
pub const Where = struct {
    path: []const u8,
    side: issuez.format.review.Side,
    lines: ?issuez.format.review.Lines,

    pub fn format(x: Where, w: *Writer) Writer.Error!void {
        try w.writeAll(x.path);
        if (x.lines) |l| try w.print(":{f}", .{l});
        if (x.side == .old) try w.writeAll(" (old)");
    }
};

pub fn revision(p: *const model.Patch, head: Oid) RevisionName {
    return .{ .number = p.numberOf(head), .head = head };
}

/// `revision 2`, or its commit when the patch has no such revision.
pub const RevisionName = struct {
    number: ?u32,
    head: Oid,

    pub fn format(x: RevisionName, w: *Writer) Writer.Error!void {
        if (x.number) |n| return w.print("revision {d}", .{n});
        const hex = x.head.hex();
        try w.print("revision {s}", .{hex.short()});
    }
};
