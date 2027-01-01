//! Issues, milestones and problems as JSON: the documented form of
//! `git issue ... --json` (docs/json.md), for every front end and the C
//! API. Fields may be added but never renamed or removed. Text goes
//! through `string`: git allows any bytes, JSON strings only UTF-8.

const std = @import("std");
const issuez = @import("../root.zig");

const Allocator = std.mem.Allocator;
pub const Stringify = std.json.Stringify;
const Issue = issuez.engine.Issue;
const Projection = issuez.projection.Projection;

pub fn begin(w: *std.Io.Writer) Stringify {
    return .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
}

/// The newline after the value.
pub fn end(s: *Stringify) std.Io.Writer.Error!void {
    try s.writer.writeAll("\n");
}

pub const Error = Stringify.Error || Allocator.Error;

const Conflict = issuez.model.issue.Conflict;

/// `"conflicts": [...]`.
fn conflicts(s: *Stringify, list: []const Conflict) Error!void {
    try s.objectField("conflicts");
    try s.beginArray();
    for (list) |c| try conflict(s, c, null);
    try s.endArray();
}

/// One conflict. `status` adds the issue's `id` first.
pub fn conflict(s: *Stringify, c: Conflict, id: ?[]const u8) Error!void {
    try s.beginObject();
    if (id) |v| try field(s, "id", v);
    // The key, `Description` or `Comment 3f9a1c2`.
    var buf: [32]u8 = undefined;
    try s.objectField("field");
    switch (c.target) {
        .field => |k| try string(s, k),
        else => try s.write(std.fmt.bufPrint(&buf, "{f}", .{c.target}) catch unreachable),
    }
    try field(s, "kept", c.value);
    try field(s, "lost", c.lost);
    try s.endObject();
}

/// A JSON string. Bytes that aren't UTF-8 become U+FFFD (maximal subparts,
/// `std.unicode.fmtUtf8`), so text is always a string, never the array of
/// numbers `Stringify.write` makes of it.
pub fn string(s: *Stringify, v: []const u8) Error!void {
    if (std.unicode.utf8ValidateSlice(v)) return s.write(v);
    try s.beginWriteRaw();
    try s.writer.writeByte('"');
    var e: Escaping = .{ .out = s.writer, .options = s.options };
    try e.interface.print("{f}", .{std.unicode.fmtUtf8(v)});
    try s.writer.writeByte('"');
    s.endWriteRaw();
}

/// Escapes what is written to it as JSON string characters. Escaping works
/// byte by byte (`escape_unicode` is off), so any split of the input is fine.
const Escaping = struct {
    out: *std.Io.Writer,
    options: Stringify.Options,
    interface: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const e: *Escaping = @alignCast(@fieldParentPtr("interface", w));
        std.debug.assert(!e.options.escape_unicode);
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try Stringify.encodeJsonStringChars(d, e.options, e.out);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| try Stringify.encodeJsonStringChars(last, e.options, e.out);
        return n + last.len * splat;
    }
};

/// `"key": value`, with text and lists of text through `string`.
pub fn field(s: *Stringify, key: []const u8, value: anytype) Error!void {
    try s.objectField(key);
    const T = @TypeOf(value);
    if (comptime isText(T)) return string(s, value);
    if (comptime isSlice(T) and isText(std.meta.Elem(T))) {
        try s.beginArray();
        for (value) |v| try string(s, v);
        return s.endArray();
    }
    try s.write(value);
}

fn isSlice(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.size == .slice,
        else => false,
    };
}

fn isText(comptime T: type) bool {
    return isSlice(T) and std.meta.Elem(T) == u8;
}

pub fn optional(s: *Stringify, key: []const u8, value: ?[]const u8) Error!void {
    try s.objectField(key);
    if (value) |v| try string(s, v) else try s.write(null);
}

fn time(s: *Stringify, key: []const u8, t: i64, tz: i16) Error!void {
    try s.objectField(key);
    try s.print("\"{f}\"", .{issuez.format.time.IsoDate{ .time = t, .tz = tz, .rfc3339 = true }});
}

fn date(s: *Stringify, key: []const u8, d: ?issuez.format.fields.Date) Error!void {
    try s.objectField(key);
    if (d) |v| try s.print("\"{f}\"", .{v}) else try s.write(null);
}

fn person(s: *Stringify, key: []const u8, sig: issuez.backend.object.Signature) Error!void {
    try s.objectField(key);
    try s.beginObject();
    try field(s, "name", sig.name);
    try field(s, "email", sig.email);
    try s.endObject();
}

pub const IssueOptions = struct {
    /// Description and comments.
    full: bool = false,
    /// Problems, effective milestone and workflow, progress.
    projection: ?Projection = null,
    /// What counts as done, for `closed`: the repository's
    /// (`Repo.doneStates()`). Null: the projection's, else the defaults.
    done_states: ?[]const []const u8 = null,
    /// In a clone that sends through a forge: `"waiting"`, the forge's
    /// repository when what was sent isn't back yet, else null. Left out
    /// (no key) elsewhere.
    waiting: ?struct { site: ?[]const u8 } = null,
    /// `.gitissuez`'s mirrors, for `"forge_ids"`; none: an empty list.
    mirrors: []const issuez.repo_config.Mirror = &.{},
    /// Of a patch: what merging it would do, as `"merge"` in `"patch"`.
    merge: ?issuez.patch_merge.Preview = null,
};

/// `"closed"`: who closed a done issue and when (`view.closure`), null
/// for an issue that isn't done or was created done.
fn closed(s: *Stringify, i: Issue, options: IssueOptions) Error!void {
    const done = options.done_states orelse if (options.projection) |p|
        p.options.done_states
    else
        &issuez.format.core.default_done_states;
    try s.objectField("closed");
    const c = issuez.view.closure(i, done) orelse return s.write(null);
    try s.beginObject();
    try person(s, "author", c.at);
    try optional(s, "author_id", c.author_id);
    try time(s, "date", c.at.time, c.at.tz_offset_minutes);
    const hex = c.commit.hex();
    try field(s, "commit", hex.slice());
    try s.endObject();
}

pub fn issue(s: *Stringify, arena: Allocator, i: Issue, options: IssueOptions) Error!void {
    try s.beginObject();
    try field(s, "id", i.id);
    try field(s, "short_id", issuez.format.uuid.shortId(i.id));
    // The default mirror's number, as `#n` names it; `forge_ids` has all.
    try s.objectField("number");
    try s.write(issuez.forge_ids.numberOnDefault(options.mirrors, i.provider_ids));
    try s.objectField("forge_ids");
    try s.beginArray();
    for (try issuez.forge_ids.of(arena, options.mirrors, i.provider_ids)) |f| {
        try s.beginObject();
        try field(s, "mirror", f.mirror);
        try field(s, "label", f.label);
        try field(s, "id", try std.fmt.allocPrint(arena, "{f}", .{f}));
        try field(s, "number", f.number);
        try field(s, "url", f.url);
        try s.endObject();
    }
    try s.endArray();
    try field(s, "title", i.title);
    try field(s, "state", i.state.text());
    try field(s, "deleted", i.deleted);
    try field(s, "labels", i.labels);
    try optional(s, "assignee", if (i.assignee) |a| a.email else i.field("Assignee"));
    try s.objectField("assignees");
    try s.beginArray();
    for (i.assignees) |a| try string(s, a.email);
    try s.endArray();
    try optional(s, "priority", i.field("Priority"));
    // The linked milestone's current name; the copy in `fields` is as written.
    const at = if (options.projection) |p| p.find(i.id) else null;
    const milestone_name = if (at) |x| options.projection.?.ownMilestoneName(x) else i.milestone;
    try optional(s, "milestone", milestone_name);
    try optional(s, "milestone_id", i.milestone_id);
    try optional(s, "parent", i.parent);
    try field(s, "blocked_by", i.blocked_by);
    try date(s, "start", i.start_date);
    try date(s, "due", i.due_date);
    try s.objectField("estimate_minutes");
    try s.write(i.estimate_minutes);
    try optional(s, "workflow", i.workflow);
    try optional(s, "rank", i.rank);
    try field(s, "locked", i.locked);
    try optional(s, "lock_reason", i.lock_reason);
    try optional(s, "ref", i.ref);
    try field(s, "refs", i.refs);
    try person(s, "author", i.author);
    try time(s, "created", i.created, i.author.tz_offset_minutes);
    try time(s, "updated", i.updated, i.updated_tz_offset_minutes);
    try s.objectField("fields");
    try s.beginObject();
    for (i.fields) |f| try field(s, f.key, f.value);
    try s.endObject();
    try conflicts(s, i.conflicts);
    try s.objectField("attachments");
    try s.beginArray();
    for (i.attachments) |a| try attachment(s, a, null);
    try s.endArray();
    try s.objectField("reactions");
    try s.beginArray();
    for (i.reactions) |r| {
        try s.beginObject();
        if (r.target) |t| {
            const hex = t.hex();
            try field(s, "comment", hex.slice());
        } else try optional(s, "comment", null);
        try field(s, "emoji", r.emoji);
        try s.objectField("users");
        try s.beginArray();
        for (r.users) |u| try string(s, u.email);
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
    try closed(s, i, options);
    try field(s, "kind", @tagName(i.kind));
    try s.objectField("patch");
    if (i.patch) |*p| try patch(s, arena, &i, p, options.merge) else try s.write(null);
    if (options.waiting) |w| try optional(s, "waiting", w.site);
    if (options.projection) |p| if (p.find(i.id)) |idx| {
        try optional(s, "effective_milestone_id", p.milestone[idx]);
        try optional(s, "effective_milestone", p.milestoneName(idx));
        try optional(s, "effective_workflow", p.workflow(idx));
        try s.objectField("progress");
        if (p.progress(idx)) |pr| {
            try s.beginObject();
            try field(s, "closed", pr.closed);
            try field(s, "total", pr.total);
            try s.endObject();
        } else try s.write(null);
        try field(s, "blocked", p.activelyBlocked(idx));
        try s.objectField("problems");
        try s.beginArray();
        for (p.problemsOf(idx)) |pr| try problem(s, arena, pr);
        try s.endArray();
    };
    if (options.full) {
        try optional(s, "original_author", i.original_author);
        try optional(s, "original_id", i.original_id);
        try field(s, "description", i.description);
        try history(s, "description_history", i.description_history);
        try changes(s, "created_changes", i.created_changes);
        try s.objectField("comments");
        try s.beginArray();
        for (i.comments) |c| {
            try s.beginObject();
            const hex = c.oid.hex();
            try field(s, "id", hex.slice());
            try field(s, "kind", @tagName(c.kind));
            try person(s, "author", c.author);
            try time(s, "date", c.author.time, c.author.tz_offset_minutes);
            try field(s, "subject", c.subject);
            try field(s, "text", try std.mem.join(arena, "\n", c.body));
            try optional(s, "state_change", if (c.state_change) |st| st.text() else null);
            try field(s, "merge", c.is_merge);
            try field(s, "edited", c.edited);
            try field(s, "deleted", c.deleted);
            try field(s, "purged", c.purged);
            try field(s, "attachments", c.attachments);
            try optional(s, "original_author", c.original_author);
            try optional(s, "original_id", c.original_id);
            try history(s, "history", c.history);
            try changes(s, "changes", c.changes);
            try discussion(s, &i, c);
            try s.endObject();
        }
        try s.endArray();
    }
    try s.endObject();
}

/// The full ID, or null.
pub fn oid(
    s: *Stringify,
    key: []const u8,
    value: ?issuez.backend.object.Oid,
) Error!void {
    if (value) |v| {
        const hex = v.hex();
        try field(s, key, hex.slice());
    } else try optional(s, key, null);
}

/// What a comment has in a discussion: what it answers, where it is on,
/// its verdict.
fn discussion(s: *Stringify, i: *const Issue, c: issuez.model.issue.Comment) Error!void {
    try oid(s, "reply_to", c.reply_to);
    try field(s, "resolved", c.resolved);
    try s.objectField("anchor");
    if (c.anchor) |a| {
        try s.beginObject();
        try oid(s, "revision", a.revision);
        try place(s, a.path, a.side, a.lines);
        try s.endObject();
    } else try s.write(null);
    try s.objectField("review");
    const reviews = if (i.patch) |p| p.reviews else &.{};
    for (reviews) |r| if (r.commit.eql(c.oid)) {
        try s.beginObject();
        try field(s, "verdict", r.verdict.text());
        try oid(s, "revision", r.revision);
        try s.endObject();
        return;
    };
    try s.write(null);
}

/// `"path"`, `"side"` and `"lines"`, null for the whole file.
fn place(
    s: *Stringify,
    path: []const u8,
    side: issuez.format.review.Side,
    lines: ?issuez.format.review.Lines,
) Error!void {
    try field(s, "path", path);
    try field(s, "side", @tagName(side));
    try s.objectField("lines");
    if (lines) |l| {
        try s.beginObject();
        try field(s, "first", l.first);
        try field(s, "last", l.last);
        try s.endObject();
    } else try s.write(null);
}

fn patch(
    s: *Stringify,
    arena: Allocator,
    i: *const Issue,
    p: *const issuez.model.patch.Patch,
    merge: ?issuez.patch_merge.Preview,
) Error!void {
    try s.beginObject();
    try optional(s, "base", p.base);
    try optional(s, "head", p.head);
    try field(s, "draft", p.draft);
    try field(s, "merged", issuez.model.patch.isMerged(i));
    try oid(s, "merged_revision", p.merged_revision);
    // Counted from 1.
    try s.objectField("current");
    try s.write(if (p.current) |c| c + 1 else null);
    try s.objectField("revisions");
    try s.beginArray();
    for (p.revisions, 1..) |r, n| {
        try s.beginObject();
        try field(s, "number", n);
        try oid(s, "commit", r.head);
        try oid(s, "base", r.base);
        try oid(s, "recorded_in", r.recorded_in);
        try person(s, "author", r.author);
        try time(s, "date", r.author.time, r.author.tz_offset_minutes);
        try s.endObject();
    }
    try s.endArray();
    try field(s, "closes", p.closes);
    try s.objectField("reviewers");
    try s.beginArray();
    for (p.reviewers) |a| try string(s, a.email);
    try s.endArray();
    try s.objectField("approved_by");
    try s.beginArray();
    for (try p.approvals(arena)) |r| try string(s, r.author.email);
    try s.endArray();
    try s.objectField("changes_requested_by");
    try s.beginArray();
    for (try p.changeRequests(arena)) |r| try string(s, r.author.email);
    try s.endArray();
    if (merge) |m| {
        try s.objectField("merge");
        try mergePreview(s, arena, m);
    }
    try s.endObject();
}

/// `{ "obstacles", "contained", "conflicts", "closes" }`.
fn mergePreview(
    s: *Stringify,
    arena: Allocator,
    m: issuez.patch_merge.Preview,
) Error!void {
    try s.beginObject();
    try obstacles(s, arena, m.obstacles);
    try field(s, "contained", m.contained);
    if (m.conflicts) |c| try field(s, "conflicts", c) else try optional(s, "conflicts", null);
    try closes(s, m.closes);
    try s.endObject();
}

/// `"obstacles"`: `{ "kind", "description", "have", "need", "by", "id" }`.
pub fn obstacles(
    s: *Stringify,
    arena: Allocator,
    list: []const issuez.model.patch.Obstacle,
) Error!void {
    try s.objectField("obstacles");
    try s.beginArray();
    for (list) |o| {
        try s.beginObject();
        try field(s, "kind", @tagName(o));
        try field(s, "description", try std.fmt.allocPrint(arena, "{f}", .{o}));
        try s.objectField("have");
        try s.write(if (o == .approvals) o.approvals.have else null);
        try s.objectField("need");
        try s.write(if (o == .approvals) o.approvals.need else null);
        try optional(s, "by", switch (o) {
            .changes_requested => |r| r.author.email,
            else => null,
        });
        try optional(s, "id", if (o == .blocked_by) o.blocked_by else null);
        try s.endObject();
    }
    try s.endArray();
}

/// `"closes"`: what became, or would become, of the issues a patch closes:
/// `{ "id", "title", "result", "problem" }`.
pub fn closes(s: *Stringify, list: []const issuez.patches.Closing) Error!void {
    try s.objectField("closes");
    try s.beginArray();
    for (list) |c| {
        try s.beginObject();
        try field(s, "id", c.id);
        try field(s, "title", c.title);
        try field(s, "result", @tagName(c.result));
        try optional(s, "problem", switch (c.result) {
            .refused => |e| issuez.errors.describe(e) orelse @errorName(e),
            else => null,
        });
        try s.endObject();
    }
    try s.endArray();
}

/// A patch's threads where they are in some version of its files.
pub const Threads = struct {
    /// With the drafts among them (`Drafts.preview`), of which `drafts` are
    /// the IDs.
    issue: *const Issue,
    threads: []const issuez.code.PlacedThread,
    drafts: []const issuez.backend.object.Oid = &.{},
};

/// `{ "id", "resolved", "outdated", "place", "anchor", "comments" }` each.
pub fn threads(s: *Stringify, arena: Allocator, t: Threads) Error!void {
    const all = t.issue.comments;
    try s.beginArray();
    for (t.threads) |x| {
        const root = all[x.thread.root];
        try s.beginObject();
        try oid(s, "id", root.oid);
        try field(s, "resolved", x.thread.resolved);
        try field(s, "outdated", if (x.place) |at| at == .outdated else false);
        try s.objectField("place");
        const at = if (x.place) |at| (if (at == .at) at.at else null) else null;
        if (at) |a| {
            try s.beginObject();
            try place(s, a.path, a.side, a.lines);
            try s.endObject();
        } else try s.write(null);
        try s.objectField("comments");
        try s.beginArray();
        try threadComment(s, arena, t, root);
        for (x.thread.replies) |r| try threadComment(s, arena, t, all[r]);
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
}

fn threadComment(
    s: *Stringify,
    arena: Allocator,
    t: Threads,
    c: issuez.model.issue.Comment,
) Error!void {
    const draft = for (t.drafts) |d| {
        if (d.eql(c.oid)) break true;
    } else false;
    try s.beginObject();
    try oid(s, "id", c.oid);
    try person(s, "author", c.author);
    try time(s, "date", c.author.time, c.author.tz_offset_minutes);
    try field(s, "text", try c.currentText(arena));
    try field(s, "draft", draft);
    try field(s, "edited", c.edited);
    try field(s, "deleted", c.deleted);
    try field(s, "purged", c.purged);
    try discussion(s, t.issue, c);
    try s.endObject();
}

/// What a commit changed: `{ "key", "op", "old", "new" }`, values as
/// written, null for none.
fn changes(s: *Stringify, key: []const u8, list: []const issuez.model.issue.Change) Error!void {
    try s.objectField(key);
    try s.beginArray();
    for (list) |c| {
        try s.beginObject();
        try field(s, "key", c.key);
        try field(s, "op", @tagName(c.op));
        try optional(s, "old", c.old);
        try optional(s, "new", c.new);
        try s.endObject();
    }
    try s.endArray();
}

/// Every version, oldest first: `{ "id", "kind", "author", "date", "text" }`.
fn history(s: *Stringify, key: []const u8, list: []const issuez.model.issue.Revision) Error!void {
    try s.objectField(key);
    try s.beginArray();
    for (list) |r| {
        try s.beginObject();
        const hex = r.oid.hex();
        try field(s, "id", hex.slice());
        try field(s, "kind", @tagName(r.kind));
        try person(s, "author", r.author);
        try time(s, "date", r.author.time, r.author.tz_offset_minutes);
        try field(s, "text", r.text);
        try s.endObject();
    }
    try s.endArray();
}

/// `attach ls`: with each one's availability.
pub fn attachmentList(s: *Stringify, entries: []const issuez.attachments.Entry) Error!void {
    try s.beginArray();
    for (entries) |e| try attachment(s, e.attachment, @tagName(e.availability));
    try s.endArray();
}

pub fn attachment(
    s: *Stringify,
    a: issuez.model.issue.Attachment,
    availability: ?[]const u8,
) Error!void {
    try s.beginObject();
    try field(s, "id", a.id);
    try field(s, "name", a.name);
    try field(s, "media_type", a.media.mediaType());
    try field(s, "size", a.size);
    try field(s, "sha256", a.sha256.slice());
    const hex = a.added_in.hex();
    try field(s, "added_in", hex.slice());
    try person(s, "added_by", a.added_by);
    if (availability) |v| try field(s, "availability", v);
    try s.endObject();
}

/// Open ones, or `all`.
pub const MilestonesOptions = struct {
    /// Completed and retired ones too, not only the open ones.
    all: bool = false,
};

pub fn milestones(
    s: *Stringify,
    list: []const issuez.milestone.Milestone,
    options: MilestonesOptions,
) Error!void {
    try s.beginArray();
    for (list) |m| if (options.all or m.status == .open) try milestone(s, m);
    try s.endArray();
}

pub fn milestone(s: *Stringify, m: issuez.milestone.Milestone) Error!void {
    try s.beginObject();
    try milestoneFields(s, m);
    try s.endObject();
}

fn milestoneFields(s: *Stringify, m: issuez.milestone.Milestone) Error!void {
    try field(s, "id", m.id);
    try field(s, "short_id", issuez.format.uuid.shortId(m.id));
    try field(s, "name", m.name);
    try field(s, "status", @tagName(m.status));
    try date(s, "due", m.due);
    try field(s, "description", m.description);
    try s.objectField("blocked_by");
    try s.write(m.blocked_by);
    try field(s, "blocked", m.blocked);
    try conflicts(s, m.conflicts);
}

pub fn milestoneDetail(
    s: *Stringify,
    arena: Allocator,
    m: issuez.milestone.Milestone,
    p: Projection,
) Error!void {
    try s.beginObject();
    try milestoneFields(s, m);
    const progress = try p.milestoneProgress(arena, m.id);
    try s.objectField("progress");
    try s.beginObject();
    try field(s, "closed", progress.closed);
    try field(s, "total", progress.total);
    try s.endObject();
    try s.objectField("issues");
    try s.beginArray();
    for (try p.milestoneIssues(arena, m.id)) |i| try s.write(p.issues[i].id);
    try s.endArray();
    try s.endObject();
}

pub fn problem(s: *Stringify, arena: Allocator, p: issuez.projection.Problem) Error!void {
    try s.beginObject();
    try field(s, "kind", @tagName(p.kind));
    try optional(s, "other", p.other);
    try optional(s, "key", p.key);
    try optional(s, "value", p.value);
    try field(s, "description", std.fmt.allocPrint(arena, "{f}", .{p}) catch
        if (p.kind == .invalid_value) "invalid value" else p.kind.describe());
    try s.endObject();
}

const Diff = issuez.backend.diff.Diff;

/// The keys of a diff, in an object the caller began: `"added"`,
/// `"deleted"`, `"too_long"` and `"files"`.
pub fn diff(s: *Stringify, d: Diff) Error!void {
    try field(s, "added", d.added());
    try field(s, "deleted", d.deleted());
    try field(s, "too_long", d.too_long);
    try s.objectField("files");
    try s.beginArray();
    for (d.files) |f| {
        try s.beginObject();
        try field(s, "status", @tagName(f.status));
        try field(s, "path", f.path());
        const moved = f.status == .renamed or f.status == .copied;
        try optional(s, "old_path", if (moved) f.old.?.path else null);
        try mode(s, "old_mode", f.old);
        try mode(s, "new_mode", f.new);
        try field(s, "similarity", f.similarity);
        try field(s, "binary", f.binary);
        try field(s, "added", f.added);
        try field(s, "deleted", f.deleted);
        try s.objectField("hunks");
        try s.beginArray();
        for (f.hunks) |h| {
            try s.beginObject();
            try field(s, "old_start", h.old_start);
            try field(s, "old_count", h.old_count);
            try field(s, "new_start", h.new_start);
            try field(s, "new_count", h.new_count);
            try field(s, "section", h.section);
            try s.objectField("lines");
            try s.beginArray();
            for (h.lines) |l| {
                try s.beginObject();
                try field(s, "kind", @tagName(l.kind));
                try s.objectField("old");
                try s.write(if (l.old > 0) l.old else null);
                try s.objectField("new");
                try s.write(if (l.new > 0) l.new else null);
                try field(s, "text", l.text);
                try s.endObject();
            }
            try s.endArray();
            try s.endObject();
        }
        try s.endArray();
        try s.endObject();
    }
    try s.endArray();
}

fn mode(s: *Stringify, key: []const u8, side: ?issuez.backend.diff.File.Side) Error!void {
    try s.objectField(key);
    if (side) |x| try s.print("\"{o:0>6}\"", .{x.mode}) else try s.write(null);
}

/// `"commits"`: what became of each commit between two revisions, with
/// its key.
pub fn rangeDiff(s: *Stringify, r: issuez.backend.diff.RangeDiff) Error!void {
    try s.objectField("commits");
    try s.beginArray();
    for (r.pairs) |p| {
        try s.beginObject();
        try field(s, "change", @tagName(p.change));
        try oid(s, "old", if (p.old) |c| c.oid else null);
        try oid(s, "new", if (p.new) |c| c.oid else null);
        try field(s, "subject", p.subject);
        try field(s, "diff", p.diff);
        try s.endObject();
    }
    try s.endArray();
}

const testing = std.testing;
const GitSim = issuez.backend.GitSim;
const TestRepo = @import("test_repo.zig").TestRepo;

/// Writes with `render` and parses the result back.
fn roundTrip(arena: Allocator, render: anytype, args: anytype) !std.json.Value {
    var out: std.Io.Writer.Allocating = .init(arena);
    var s = begin(&out.writer);
    try @call(.auto, render, .{&s} ++ args);
    try end(&s);
    // The parser rejects text that isn't UTF-8.
    return std.json.parseFromSliceLeaky(std.json.Value, arena, out.written(), .{});
}

fn expectKeys(expected: []const []const u8, v: std.json.Value) !void {
    const keys = v.object.keys();
    testing.expectEqual(expected.len, keys.len) catch |err| {
        for (keys) |k| std.debug.print("{s}\n", .{k});
        return err;
    };
    for (expected, keys) |e, k| try testing.expectEqualStrings(e, k);
}

const ada: issuez.backend.object.Signature = .{
    .name = "Ada",
    .email = "ada@example.com",
    .time = 1760999758,
    .tz_offset_minutes = 330,
};

test "the documented keys, in order" {
    // docs/json.md promises these. Adding a key means adding it here and
    // there; renaming or removing one breaks scripts.
    const issue_keys = [_][]const u8{
        "id",           "short_id", "number",     "forge_ids",   "title",     "state",
        "deleted",      "labels",   "assignee",   "assignees",   "priority",  "milestone",
        "milestone_id", "parent",   "blocked_by", "start",       "due",       "estimate_minutes",
        "workflow",     "rank",     "locked",     "lock_reason", "ref",       "refs",
        "author",       "created",  "updated",    "fields",      "conflicts", "attachments",
        "reactions",    "closed",   "kind",       "patch",
    };
    const projection_keys = [_][]const u8{
        "effective_milestone_id", "effective_milestone", "effective_workflow", "progress",
        "blocked",                "problems",
    };
    const full_keys = [_][]const u8{
        "original_author",     "original_id",     "description",
        "description_history", "created_changes", "comments",
    };
    const comment_keys = [_][]const u8{
        "id",              "kind",        "author",  "date",    "subject",  "text",
        "state_change",    "merge",       "edited",  "deleted", "purged",   "attachments",
        "original_author", "original_id", "history", "changes", "reply_to", "resolved",
        "anchor",          "review",
    };
    const revision_keys = [_][]const u8{ "id", "kind", "author", "date", "text" };
    const attachment_keys = [_][]const u8{
        "id", "name", "media_type", "size", "sha256", "added_in", "added_by", "availability",
    };
    const milestone_keys = [_][]const u8{
        "id",          "short_id",   "name",    "status",    "due",
        "description", "blocked_by", "blocked", "conflicts",
    };
    const problem_keys = [_][]const u8{ "kind", "other", "key", "value", "description" };

    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(7);
    const catalog = issuez.milestone.Catalog(GitSim).init(sim);
    _ = try catalog.create(
        arena,
        .{ .name = "v1", .due = .{ .year = 2026, .month = 12, .day = 1 } },
        .{},
    );
    const created = try repo.create(arena, .{ .title = "Epic" }, .{});
    const ref = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{created.id});
    _ = try repo.comment(arena, ref, .{ .text = "Hello" }, .{});
    const issues = try repo.loadAll(arena);
    // As another tool could write it, for a problem.
    issues[0].parent = "00000000-0000-4000-8000-000000000000";
    const proj = try issuez.projection.build(arena, issues, .{});

    const short = try roundTrip(arena, issue, .{ arena, issues[0], IssueOptions{} });
    try expectKeys(&issue_keys, short);
    const projected = try roundTrip(
        arena,
        issue,
        .{ arena, issues[0], IssueOptions{ .projection = proj } },
    );
    try expectKeys(&(issue_keys ++ projection_keys), projected);
    const full = try roundTrip(
        arena,
        issue,
        .{ arena, issues[0], IssueOptions{ .full = true, .projection = proj } },
    );
    try expectKeys(&(issue_keys ++ projection_keys ++ full_keys), full);
    try expectKeys(&comment_keys, full.object.get("comments").?.array.items[0]);
    const first = full.object.get("comments").?.array.items[0].object;
    try expectKeys(&revision_keys, first.get("history").?.array.items[0]);
    try expectKeys(&revision_keys, full.object.get("description_history").?.array.items[0]);
    const problems = projected.object.get("problems").?.array.items;
    try testing.expectEqualStrings("parent_missing", problems[0].object.get("kind").?.string);
    try expectKeys(&problem_keys, problems[0]);

    const a: issuez.model.issue.Attachment = .{
        .id = "720964d9-80f3-4953-bf91-3b32b2897504",
        .media = .png,
        .size = 45,
        .sha256 = .of("png"),
        .name = "shot.png",
        .added_in = issues[0].root,
        .added_by = ada,
    };
    try expectKeys(&attachment_keys, try roundTrip(arena, attachment, .{ a, "local" }));
    const listed = try roundTrip(arena, attachment, .{ a, null });
    try expectKeys(attachment_keys[0 .. attachment_keys.len - 1], listed);

    const ms = (try catalog.list(arena))[0];
    try expectKeys(&milestone_keys, try roundTrip(arena, milestone, .{ms}));
    const detail = try roundTrip(arena, milestoneDetail, .{ arena, ms, proj });
    try expectKeys(&(milestone_keys ++ [_][]const u8{ "progress", "issues" }), detail);
}

test "the documented keys of patches" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(9);
    const T = @import("test_repo.zig");
    const base = try T.codeWith(repo, arena, &.{}, "base\n", &.{.{ "a", "1\n" }});
    const head = try T.codeWith(repo, arena, &.{base}, "head\n", &.{.{ "a", "2\n" }});
    try sim.updateRefs(&.{.{ .name = "refs/heads/main", .op = .{ .create = base } }});
    const bug = try repo.create(arena, .{ .title = "Bug" }, .{});
    const p = try repo.create(arena, .{ .title = "Fix", .patch = .{
        .base = "main",
        .revision = .{ .head = head, .base = base },
        .closes = &.{bug.id},
        .reviewers = &.{.{ .uuid = null, .email = "bob@example.com" }},
    } }, .{});
    var code: issuez.code.Code(GitSim) = .init(arena, sim);
    const lines: issuez.format.review.Lines = .{ .first = 1, .last = 1 };
    const said = try repo.comment(arena, p.id, .{ .text = "Why?", .about = .{
        .anchor = try code.anchor(head, base, .{ .path = "a", .lines = lines }),
    } }, .{});
    _ = try repo.comment(arena, p.id, .{ .text = "No.", .author = ada, .about = .{
        .review = .{ .verdict = .request_changes, .revision = head },
    } }, .{});
    const drafts: issuez.Drafts(GitSim) = .init(repo);
    const draft = try drafts.add(arena, p.id, .{ .text = "Because", .reply_to = said.tip });

    const found = (try repo.find(arena, p.id)).?;
    const merge = try issuez.PatchMerge(GitSim).init(repo, null).preview(arena, p.id, .{
        .exactly = .{ .required_approvals = 1 },
    });
    const v = try roundTrip(arena, issue, .{ arena, found, IssueOptions{
        .full = true,
        .merge = merge,
    } });
    try testing.expectEqualStrings("patch", v.object.get("kind").?.string);
    const o = v.object.get("patch").?;
    try expectKeys(&.{
        "base",                 "head",      "draft",  "merged",    "merged_revision",
        "current",              "revisions", "closes", "reviewers", "approved_by",
        "changes_requested_by", "merge",
    }, o);
    try testing.expectEqual(@as(i64, 1), o.object.get("current").?.integer);
    try expectKeys(
        &.{ "number", "commit", "base", "recorded_in", "author", "date" },
        o.object.get("revisions").?.array.items[0],
    );
    const m = o.object.get("merge").?;
    try expectKeys(&.{ "obstacles", "contained", "conflicts", "closes" }, m);
    const why = m.object.get("obstacles").?.array.items;
    try expectKeys(&.{ "kind", "description", "have", "need", "by", "id" }, why[0]);
    try testing.expectEqualStrings(
        "Ada requested changes",
        why[0].object.get("description").?.string,
    );
    try testing.expectEqual(@as(i64, 1), why[1].object.get("need").?.integer);
    try testing.expectEqual(@as(usize, 0), m.object.get("conflicts").?.array.items.len);
    try expectKeys(
        &.{ "id", "title", "result", "problem" },
        m.object.get("closes").?.array.items[0],
    );
    const wrapped = struct {
        fn f(st: *Stringify, x: Diff) Error!void {
            try st.beginObject();
            try diff(st, x);
            try st.endObject();
        }
    }.f;
    const d = try roundTrip(arena, wrapped, .{try sim.diffCommits(arena, base, head, .{})});
    try expectKeys(&.{ "added", "deleted", "too_long", "files" }, d);
    const file = d.object.get("files").?.array.items[0];
    try expectKeys(&.{
        "status",     "path",   "old_path", "old_mode", "new_mode",
        "similarity", "binary", "added",    "deleted",  "hunks",
    }, file);
    try testing.expectEqualStrings("100644", file.object.get("old_mode").?.string);
    const hunk = file.object.get("hunks").?.array.items[0];
    try expectKeys(&.{
        "old_start", "old_count", "new_start", "new_count", "section", "lines",
    }, hunk);
    const line = hunk.object.get("lines").?.array.items[0];
    try expectKeys(&.{ "kind", "old", "new", "text" }, line);
    try testing.expect(line.object.get("new").? == .null);

    const review = v.object.get("comments").?.array.items[1].object.get("review").?;
    try expectKeys(&.{ "verdict", "revision" }, review);
    try testing.expectEqualStrings("request-changes", review.object.get("verdict").?.string);

    const seen = try drafts.preview(arena, p.id);
    const listed = try roundTrip(arena, threads, .{ arena, Threads{
        .issue = &seen.issue,
        .threads = try code.threads(
            &seen.issue,
            .{ .revision = .{ .head = head, .base = base } },
            "a",
        ),
        .drafts = seen.drafts,
    } });
    try testing.expectEqual(@as(usize, 1), listed.array.items.len);
    const t = listed.array.items[0];
    try expectKeys(&.{ "id", "resolved", "outdated", "place", "comments" }, t);
    try expectKeys(&.{ "path", "side", "lines" }, t.object.get("place").?);
    const comments = t.object.get("comments").?.array.items;
    try expectKeys(&.{
        "id",     "author",   "date",     "text",   "draft",  "edited", "deleted",
        "purged", "reply_to", "resolved", "anchor", "review",
    }, comments[1]);
    try testing.expect(comments[1].object.get("draft").?.bool);
    try testing.expectEqualStrings(
        try draft.hexAlloc(arena),
        comments[1].object.get("id").?.string,
    );
    try expectKeys(
        &.{ "revision", "path", "side", "lines" },
        comments[0].object.get("anchor").?,
    );
}

test "values: nulls, dates, times with the author's offset" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(8);
    for ([_]i16{ 330, -90, 0 }) |tz| {
        var author = ada;
        author.tz_offset_minutes = tz;
        _ = try repo.create(arena, .{
            .title = "Dated",
            .labels = &.{ "ui", "bug" },
            .assignees = &.{
                .{ .uuid = "11111111-2222-4333-8444-555555555555", .email = "ada@example.com" },
            },
            .due_date = .{ .year = 2028, .month = 2, .day = 29 },
            .estimate_minutes = 90,
            .author = author,
        }, .{});
    }
    _ = try repo.create(arena, .{ .title = "Bare", .author = ada }, .{});
    var created: [3][]const u8 = undefined;
    for (try repo.loadAll(arena)) |i| {
        const v = try roundTrip(arena, issue, .{ arena, i, IssueOptions{} });
        const o = v.object;
        if (std.mem.eql(u8, i.title, "Bare")) {
            for ([_][]const u8{
                "assignee", "priority", "milestone",        "milestone_id", "parent",
                "start",    "due",      "estimate_minutes", "workflow",     "rank",
            }) |k| try testing.expect(o.get(k).? == .null);
            try testing.expectEqual(@as(usize, 0), o.get("labels").?.array.items.len);
            try testing.expectEqual(@as(usize, 0), o.get("fields").?.object.count());
            continue;
        }
        // The email, also for the `<uuid> <email>` form.
        try testing.expectEqualStrings("ada@example.com", o.get("assignee").?.string);
        try testing.expectEqualStrings("2028-02-29", o.get("due").?.string);
        try testing.expectEqual(@as(i64, 90), o.get("estimate_minutes").?.integer);
        try testing.expectEqualStrings("ui", o.get("labels").?.array.items[0].string);
        try testing.expectEqualStrings(i.id, o.get("id").?.string);
        try testing.expectEqualStrings(i.id[0..7], o.get("short_id").?.string);
        const index: usize = switch (i.author.tz_offset_minutes) {
            330 => 0,
            -90 => 1,
            else => 2,
        };
        created[index] = o.get("created").?.string;
    }
    try testing.expectEqualStrings("2025-10-21T04:05:58+05:30", created[0]);
    try testing.expectEqualStrings("2025-10-20T21:05:58-01:30", created[1]);
    try testing.expectEqualStrings("2025-10-20T22:35:58+00:00", created[2]);

    // `updated` has the offset of whoever wrote last.
    const bare = for (try repo.loadAll(arena)) |i| {
        if (std.mem.eql(u8, i.title, "Bare")) break i;
    } else unreachable;
    var later = ada;
    later.time += 3600;
    later.tz_offset_minutes = -300;
    const ref = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{bare.id});
    _ = try repo.comment(arena, ref, .{ .text = "Later", .author = later }, .{});
    const commented = try repo.load(arena, (try repo.resolve(arena, bare.id)).one);
    const o = (try roundTrip(arena, issue, .{ arena, commented, IssueOptions{} })).object;
    try testing.expectEqualStrings("2025-10-21T04:05:58+05:30", o.get("created").?.string);
    try testing.expectEqualStrings("2025-10-20T18:35:58-05:00", o.get("updated").?.string);
    try testing.expect(o.get("closed").? == .null);

    // `closed`: the commit that set a done state, by the given done states.
    var closer = later;
    closer.name = "Bob";
    closer.email = "bob@example.com";
    const wontfix = try repo.setState(
        arena,
        ref,
        .{ .state = .{ .other = "wontfix" }, .author = closer },
        .{},
    );
    const shut = try repo.load(arena, (try repo.resolve(arena, bare.id)).one);
    const c = (try roundTrip(arena, issue, .{ arena, shut, IssueOptions{} })).object;
    const by = c.get("closed").?.object;
    try testing.expectEqualStrings(
        "bob@example.com",
        by.get("author").?.object.get("email").?.string,
    );
    try testing.expectEqualStrings("2025-10-20T18:35:58-05:00", by.get("date").?.string);
    const hex = wontfix.tip.hex();
    try testing.expectEqualStrings(hex.slice(), by.get("commit").?.string);
    try testing.expect(by.get("author_id").? == .null);
    const own: IssueOptions = .{ .done_states = &.{"closed"} };
    const not = (try roundTrip(arena, issue, .{ arena, shut, own })).object;
    try testing.expect(not.get("closed").? == .null);
}

test "text that isn't UTF-8 is still a string" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const field_value = struct {
        fn f(s: *Stringify, v: []const u8) Error!void {
            try s.beginObject();
            try field(s, "v", v);
            try s.endObject();
        }
    }.f;
    var long: std.ArrayList(u8) = .empty;
    // Longer than fmtUtf8's buffer, so the escaping writer sees it in parts.
    for (0..200) |_| try long.appendSlice(arena, "\"\\\xff\x01é");
    const cases = [_][]const u8{
        "plain",             "q\"uo\\te\ttab\x01ctl",
        "\xff\xfe bad é",
        "cut \xe2\x82",      "surrogate \xed\xa0\x80",
        "overlong \xc0\xaf", long.items,
    };
    for (cases) |c| {
        const v = try roundTrip(arena, field_value, .{c});
        const want = try std.fmt.allocPrint(arena, "{f}", .{std.unicode.fmtUtf8(c)});
        try testing.expectEqualStrings(want, v.object.get("v").?.string);
    }

    // Through an issue, where every text field takes this path.
    var world: GitSim.World = .{ .seed = 9, .clones = &.{.{ .name = "a" }} };
    var sim = try GitSim.init(arena, &world, 0);
    const repo = issuez.Repo(GitSim).init(&sim);
    const bad = "Login \xff broken";
    const created = try repo.create(arena, .{ .title = bad, .body = "Body \xfe" }, .{});
    const ref = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{created.id});
    _ = try repo.comment(arena, ref, .{ .text = "Sub \xc3\n\nText \xff" }, .{});
    const i = try repo.load(arena, (try repo.refs(arena))[0]);
    const v = try roundTrip(arena, issue, .{ arena, i, IssueOptions{ .full = true } });
    const o = v.object;
    try testing.expectEqualStrings("Login \u{FFFD} broken", o.get("title").?.string);
    try testing.expectEqualStrings("Body \u{FFFD}", o.get("description").?.string);
    const comment = o.get("comments").?.array.items[0].object;
    try testing.expectEqualStrings("Sub \u{FFFD}", comment.get("subject").?.string);
    try testing.expectEqualStrings("Text \u{FFFD}", comment.get("text").?.string);
}
