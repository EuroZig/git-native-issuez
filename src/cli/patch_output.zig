//! Patches as text, for `git issue patch` and `git issue show`.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("context.zig");
const sync_output = @import("sync_output.zig");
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
    return issuez.PatchMerge(B).init(repo, remote).preview(ctx.arena, id, .{ .base_or = rules });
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

/// Whether `about` says what this trailer of a patch's comment does.
pub fn says(trailer: []const u8) bool {
    const colon = std.mem.indexOfScalar(u8, trailer, ':') orelse return false;
    for ([_][]const u8{
        "X-Message",      "X-Reply-To",      "X-Review",          "X-Review-Anchor",
        "X-Review-Lines", "X-Review-Path",   "X-Review-Revision", "X-Review-Side",
        "X-Revision",     "X-Revision-Base",
    }) |k| if (std.mem.eql(u8, trailer[0..colon], k)) return true;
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

// ─── Merging ───────────────────────────────────────────────────────────

pub const Asked = struct {
    id: []const u8,
    strategy: issuez.patch_merge.Strategy,
    dry_run: bool,
    /// Null: merged into the branch here.
    remote: ?[]const u8,
};

/// What `patch merge` did, or why it didn't.
pub fn merged(
    out: *Writer,
    err: *Writer,
    asked: Asked,
    outcome: issuez.patch_merge.Outcome,
) Writer.Error!void {
    const short = issuez.format.uuid.shortId(asked.id);
    const m = switch (outcome) {
        .merged => |m| m,
        .refused => |list| {
            try err.writeAll("error: not merged: ");
            var can_force = true;
            for (list, 0..) |o, i| {
                try err.print("{s}{f}", .{ if (i == 0) "" else "; ", o });
                if (!o.canForce()) can_force = false;
            }
            try err.writeAll(if (can_force) "\n       --force merges it anyway\n" else "\n");
            for (list) |o| if (o == .draft)
                try err.writeAll("       'git issue patch ready' makes it ready\n");
            return;
        },
        .conflicts => |paths| {
            try err.writeAll("error: not merged: both sides changed\n");
            for (paths) |path| try err.print("         {s}\n", .{path});
            return err.writeAll("       merge the base into the branch, then 'git issue patch " ++
                "update'\n");
        },
        .superseded => |head| {
            const hex = head.hex();
            return err.print(
                "error: not merged: the patch has another revision by now ({s}); " ++
                    "look at that one first\n",
                .{hex.short()},
            );
        },
    };
    const hex = m.by.hex();
    // A dry run's commit is on no branch.
    if (asked.dry_run) {
        try out.print("Patch {s} can be merged into {s}\n", .{ short, m.base });
    } else if (m.found) {
        try out.print("Patch {s} was in {s} already, by {s}: closed\n", .{
            short, m.base, hex.short(),
        });
    } else try out.print("Merged patch {s} into {s}: {s}\n", .{ short, m.base, hex.short() });
    if (asked.dry_run) {
        for (m.closes) |c| if (c.result == .closed) try out.print("Would close {s}: {s}\n", .{
            issuez.format.uuid.shortId(c.id), c.title,
        });
        return;
    }
    sync_output.printClosed(out, err, m.closes);
    if (m.local) |l| switch (l) {
        .moved, .current, .absent => {},
        .diverged => try err.print(
            "note: your {s} has other commits, so it stays; 'git pull' brings the merge\n",
            .{m.base},
        ),
        .in_use => try err.print(
            "note: your {s} stays: changes in its work tree are in the way of the merge\n",
            .{m.base},
        ),
    };
    if (m.head_branch) |h| {
        if (h.here == .needed) try err.print(
            "note: branch {s} stays: another open patch needs it\n",
            .{h.name},
        ) else {
            if (h.remote) |r| try branch(out, err, h.name, asked.remote, r);
            try branch(out, err, h.name, null, h.here);
        }
    }
    if (m.trouble) |e| try err.print(
        "warning: merged, but then: {s}; 'git issue sync' does the rest\n",
        .{issuez.errors.describe(e) orelse @errorName(e)},
    );
}

fn branch(
    out: *Writer,
    err: *Writer,
    name: []const u8,
    remote: ?[]const u8,
    what: issuez.backend.contract.DeleteBranch,
) Writer.Error!void {
    const on = if (remote != null) " on " else "";
    const there = remote orelse "";
    switch (what) {
        .deleted => try out.print("Deleted branch {s}{s}{s}\n", .{ name, on, there }),
        .absent, .needed => {},
        .moved => try err.print("note: branch {s}{s}{s} stays: it has other commits now\n", .{
            name, on, there,
        }),
        .in_use => try err.print("note: branch {s} stays: it is checked out\n", .{name}),
    }
}

/// docs/json.md, "Patch".
pub fn mergedJson(
    arena: std.mem.Allocator,
    w: *Writer,
    asked: Asked,
    outcome: issuez.patch_merge.Outcome,
) issuez.json.Error!void {
    const json = issuez.json;
    var s = json.begin(w);
    try s.beginObject();
    try json.field(&s, "id", asked.id);
    try json.field(&s, "outcome", @tagName(outcome));
    try json.field(&s, "dry_run", asked.dry_run);
    try json.field(&s, "strategy", asked.strategy.text());
    try json.optional(&s, "remote", asked.remote);
    const m: ?issuez.patch_merge.Merged = if (outcome == .merged) outcome.merged else null;
    try json.optional(&s, "base", if (m) |x| x.base else null);
    try json.oid(&s, "revision", if (m) |x| x.revision else switch (outcome) {
        .superseded => |head| head,
        else => null,
    });
    try json.oid(&s, "by", if (m) |x| (if (asked.dry_run) null else x.by) else null);
    try json.field(&s, "found", if (m) |x| x.found else false);
    try json.optional(&s, "local", if (m) |x| (if (x.local) |l| @tagName(l) else null) else null);
    try json.obstacles(&s, arena, if (outcome == .refused) outcome.refused else &.{});
    try json.field(&s, "conflicts", if (outcome == .conflicts) outcome.conflicts else &.{});
    try json.closes(&s, if (m) |x| x.closes else &.{});
    try s.objectField("head_branch");
    const head = if (m) |x| x.head_branch else null;
    if (head) |h| {
        try s.beginObject();
        try json.field(&s, "name", h.name);
        try json.optional(&s, "remote", if (h.remote) |r| @tagName(r) else null);
        try json.field(&s, "here", @tagName(h.here));
        try s.endObject();
    } else try s.write(null);
    const trouble = if (m) |x| x.trouble else null;
    try json.optional(&s, "problem", if (trouble) |e|
        issuez.errors.describe(e) orelse @errorName(e)
    else
        null);
    try s.endObject();
    try json.end(&s);
}

// ─── Threads ───────────────────────────────────────────────────────────

/// Each thread under a line that says where it is.
pub fn threads(
    arena: std.mem.Allocator,
    w: *Writer,
    t: issuez.json.Threads,
    terminal: bool,
) (Writer.Error || std.mem.Allocator.Error)!void {
    const all = t.issue.comments;
    var first = true;
    for (t.threads) |x| {
        const root = all[x.thread.root];
        if (!x.thread.isLive(t.issue)) continue;
        if (!first) try w.writeByte('\n');
        first = false;
        const hex = root.oid.hex();
        try w.writeAll(hex.short());
        if (x.place) |place| switch (place) {
            .at => |at| try w.print(" {f}", .{where(at.path, at.side, at.lines)}),
            .outdated => {
                const a = root.anchor.?;
                try w.print(" {f} in {f}, outdated", .{
                    where(a.path, a.side, a.lines),
                    revision(&t.issue.patch.?, a.revision),
                });
            },
        };
        if (x.thread.resolved) try w.writeAll(" (resolved)");
        try w.writeByte('\n');
        try threadComment(arena, w, t, root, false, terminal);
        for (x.thread.replies) |r| try threadComment(arena, w, t, all[r], true, terminal);
    }
}

fn threadComment(
    arena: std.mem.Allocator,
    w: *Writer,
    t: issuez.json.Threads,
    c: Comment,
    reply: bool,
    terminal: bool,
) (Writer.Error || std.mem.Allocator.Error)!void {
    if (c.deleted) return;
    const indent = if (reply) "    " else "  ";
    const draft = for (t.drafts) |d| {
        if (d.eql(c.oid)) break true;
    } else false;
    const hex = c.oid.hex();
    try w.print("{s}{f} ({f}){s}{s}{s}", .{
        indent,
        Shown{ .text = c.author.name, .terminal = terminal },
        issuez.format.time.IsoDate{ .time = c.author.time, .tz = c.author.tz_offset_minutes },
        if (draft) " (draft)" else "",
        if (c.edited) " (edited)" else "",
        if (reply) " " else "",
    });
    if (reply) try w.writeAll(hex.short());
    if (t.issue.patch.?.reviewIn(c.oid)) |r|
        try w.print(" {s} {f}", .{ said(r.verdict), revision(&t.issue.patch.?, r.revision) });
    try w.writeAll(":\n");
    var lines = std.mem.splitScalar(u8, try c.currentText(arena), '\n');
    while (lines.next()) |l| if (l.len > 0) try w.print("{s}{f}\n", .{
        indent, Shown{ .text = l, .terminal = terminal },
    }) else {
        try w.writeByte('\n');
    };
}

// ─── Code ──────────────────────────────────────────────────────────────

/// How changes are printed.
pub const Look = struct {
    color: bool = false,
    /// For eyes, not for `git apply`.
    terminal: bool = false,
};

/// Someone else's text in a line. A terminal would do what it says (`\r`
/// to write over the line, `ESC[1A` over the one above), and hide from a
/// reviewer what is there: it shows as `^M` and `^[`, as in git's pager,
/// and what turns the direction of text around as `<U+202E>`.
const Shown = struct {
    text: []const u8,
    terminal: bool,

    pub fn format(s: Shown, w: *Writer) Writer.Error!void {
        if (!s.terminal) return w.writeAll(s.text);
        var i: usize = 0;
        while (i < s.text.len) {
            const c = s.text[i];
            if (c < 0x20 and c != '\t' or c == 0x7f) {
                try w.writeAll(&.{ '^', c ^ 0x40 });
                i += 1;
                continue;
            }
            const len = std.unicode.utf8ByteSequenceLength(c) catch 0;
            if (len == 0 or i + len > s.text.len or
                !std.unicode.utf8ValidateSlice(s.text[i..][0..len]))
            {
                // Not UTF-8: a lone 0x80 to 0x9f is a control character.
                try w.print("<{X:0>2}>", .{c});
                i += 1;
                continue;
            }
            const bytes = s.text[i..][0..len];
            i += len;
            const point = std.unicode.utf8Decode(bytes) catch unreachable;
            switch (point) {
                0x80...0x9f, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x2069 => try w.print(
                    "<U+{X:0>4}>",
                    .{point},
                ),
                else => try w.writeAll(bytes),
            }
        }
    }
};

test Shown {
    const t = std.testing;
    const cases = [_][2][]const u8{
        .{ "a\tgröße 漢", "a\tgröße 漢" },
        .{ "int evil();\rint good();", "int evil();^Mint good();" },
        .{ "\x1b[1A\x1b[2K\x7f", "^[[1A^[[2K^?" },
        .{ "a\u{202e}b\u{9b}", "a<U+202E>b<U+009B>" },
        .{ "a\x9b2K\xc3", "a<9B>2K<C3>" },
    };
    for (cases) |c| {
        try t.expectFmt(c[1], "{f}", .{Shown{ .text = c[0], .terminal = true }});
        try t.expectFmt(c[0], "{f}", .{Shown{ .text = c[0], .terminal = false }});
    }
}

const Paint = enum {
    head,
    hunk,
    added,
    deleted,

    fn code(p: Paint) []const u8 {
        return switch (p) {
            .head => "\x1b[1m",
            .hunk => "\x1b[36m",
            .added => "\x1b[32m",
            .deleted => "\x1b[31m",
        };
    }
};

fn painted(w: *Writer, text: []const u8, look: Look, paint: ?Paint) Writer.Error!void {
    const shown: Shown = .{ .text = text, .terminal = look.terminal };
    const p = (if (look.color) paint else null) orelse return w.print("{f}\n", .{shown});
    try w.print("{s}{f}\x1b[m\n", .{ p.code(), shown });
}

/// As `git diff` prints it, with its colors when asked to.
pub fn diff(
    arena: std.mem.Allocator,
    w: *Writer,
    d: issuez.backend.diff.Diff,
    look: Look,
) (Writer.Error || std.mem.Allocator.Error)!void {
    if (!look.color and !look.terminal) return issuez.backend.diff.write(d, w);
    for (d.files) |f| {
        var text: Writer.Allocating = .init(arena);
        issuez.backend.diff.writeFile(f, &text.writer) catch return error.OutOfMemory;
        // A line of a hunk begins with its sign, so these are none.
        var in_hunk = false;
        const all = std.mem.trimEnd(u8, text.written(), "\n");
        var lines = std.mem.splitScalar(u8, all, '\n');
        while (lines.next()) |l| {
            if (std.mem.startsWith(u8, l, "diff --git ")) in_hunk = false;
            const hunk = std.mem.startsWith(u8, l, "@@ ");
            if (hunk) in_hunk = true;
            try painted(w, l, look, if (!in_hunk) .head else if (hunk) .hunk else signPaint(l));
        }
    }
}

fn signPaint(l: []const u8) ?Paint {
    if (l.len == 0) return null;
    return switch (l[0]) {
        '+' => .added,
        '-' => .deleted,
        else => null,
    };
}

/// The files and how much of each changed, as `git diff --stat`.
pub fn stat(
    arena: std.mem.Allocator,
    w: *Writer,
    d: issuez.backend.diff.Diff,
) (Writer.Error || std.mem.Allocator.Error)!void {
    const names = try arena.alloc([]const u8, d.files.len);
    var widest: usize = 0;
    var most: u32 = 1;
    for (d.files, names) |f, *name| {
        const moved = f.status == .renamed or f.status == .copied;
        const quoted = issuez.backend.diff.quoted;
        name.* = if (moved) try std.fmt.allocPrint(arena, "{f} => {f}", .{
            quoted("", f.old.?.path), quoted("", f.path()),
        }) else try std.fmt.allocPrint(arena, "{f}", .{quoted("", f.path())});
        widest = @max(widest, @min(name.len, 60));
        most = @max(most, f.added +| f.deleted);
    }
    const bar = 40;
    for (d.files, names) |f, name| {
        try w.print(" {s}", .{name});
        try w.splatByteAll(' ', widest -| name.len);
        if (f.binary) {
            try w.writeAll(" | binary\n");
            continue;
        }
        try w.print(" | {d: >5} ", .{f.added +| f.deleted});
        for ([_]struct { u32, u8 }{ .{ f.added, '+' }, .{ f.deleted, '-' } }) |x| {
            // One that changed shows, however short the bar.
            const n = if (most <= bar) x[0] else (@as(u64, x[0]) * bar + most - 1) / most;
            try w.splatByteAll(x[1], n);
        }
        try w.writeByte('\n');
    }
    try w.print(" {d} file{s} changed, {d} added, {d} deleted\n", .{
        d.files.len,
        if (d.files.len == 1) "" else "s",
        d.added(),
        d.deleted(),
    });
}

/// As `git range-diff`: `=` the same commit, `!` changed, `<` gone, `>` new.
pub fn rangeDiff(w: *Writer, r: issuez.backend.diff.RangeDiff, look: Look) Writer.Error!void {
    for (r.pairs) |p| {
        const paint: ?Paint = if (!look.color) null else switch (p.change) {
            .same => null,
            .changed => .hunk,
            .added => .added,
            .deleted => .deleted,
        };
        if (paint) |x| try w.writeAll(x.code());
        try rangeSide(w, p.old);
        try w.print(" {c} ", .{@as(u8, switch (p.change) {
            .same => '=',
            .changed => '!',
            .added => '>',
            .deleted => '<',
        })});
        try rangeSide(w, p.new);
        try w.print(" {f}{s}\n", .{
            Shown{ .text = p.subject, .terminal = look.terminal },
            if (paint != null) "\x1b[m" else "",
        });
        for (p.diff) |l| {
            try w.writeAll("    ");
            try painted(w, l, look, signPaint(l));
        }
    }
}

fn rangeSide(w: *Writer, c: ?issuez.backend.diff.RangeDiff.Commit) Writer.Error!void {
    const x = c orelse return w.writeAll("-:  -------");
    const hex = x.oid.hex();
    try w.print("{d}:  {s}", .{ x.number, hex.short() });
}
