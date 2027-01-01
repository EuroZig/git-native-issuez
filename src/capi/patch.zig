//! Patches beyond their issue's fields: threads and where their lines are,
//! diffs, and reviews.

const std = @import("std");
const api = @import("api.zig");
const rt = @import("rt.zig");
const repo_mod = @import("repo.zig");
const read = @import("read.zig");
const write = @import("write.zig");
const issuez = @import("issuez");

const Allocator = std.mem.Allocator;
const Code = api.Code;
const Str = api.Str;
const Call = repo_mod.Call;
const Oid = issuez.backend.object.Oid;
const Issue = issuez.model.issue.Issue;
const diff_mod = issuez.backend.diff;
const review_fmt = issuez.format.review;
const uuid_fmt = issuez.format.uuid;
const Files = issuez.code.Code(repo_mod.Backend);
const Drafts = issuez.Drafts(repo_mod.Backend);

const bad_id = "not a full issue UUID";

/// The start of a call about the patch `id`.
fn begin(
    repo: ?*api.Repo,
    id: Str,
    cancel: ?*api.Cancel,
    err: ?*?*api.Error,
    out: *Call,
) ?Code {
    if (!uuid_fmt.isCanonical(id.slice())) return rt.badArgument(err, bad_id);
    out.* = Call.begin(repo, cancel) catch |e| return rt.failError(err, e, .{});
    return null;
}

/// An optional commit; `bad` when it is no object ID of this repository.
fn oidArg(c: *Call, oid: ?*const api.Oid, bad: *bool) ?Oid {
    const given = oid orelse return null;
    if (given.len == 0) return null;
    const out = rt.oidFrom(given.*);
    if (out == null or out.?.object_format != c.session.backend.objectFormat()) {
        bad.* = true;
        return null;
    }
    return out;
}

// ─── Threads ───────────────────────────────────────────────────────────

const ThreadObj = extern struct {
    public: api.Thread,
    comments: ?[*]const read.CommentObj,
};

const ThreadsObj = struct {
    arena: *std.heap.ArenaAllocator,
    items: []const ThreadObj,
};

const ThreadsQuery = struct {
    revision: ?api.Oid = null,
    work_tree: bool = false,
    drafts: bool = false,
    paths: std.ArrayList([]const u8) = .empty,
};

pub fn parseThreads(
    a: Allocator,
    ops: []const api.Op,
    problems: *rt.Problems,
) !ThreadsQuery {
    var q: ThreadsQuery = .{};
    for (ops, 0..) |op, i| {
        var check: rt.OpCheck = .at(a, problems, i);
        if (try check.reserved(op)) continue;
        switch (op.target) {
            @backingInt(api.Field.revision) => {
                check.field = .revision;
                if (op.oid.len != 0 and rt.oidFrom(op.oid) == null)
                    try check.add(.bad_format, "not an object ID");
                q.revision = if (op.oid.len == 0) null else op.oid;
            },
            @backingInt(api.Opt.work_tree) => q.work_tree = op.num != 0,
            @backingInt(api.Opt.drafts) => q.drafts = op.num != 0,
            @backingInt(api.Opt.path) => try q.paths.append(a, op.str.slice()),
            else => try check.add(.unknown_target, "not an option of issuez_patch_threads"),
        }
    }
    if (q.work_tree and q.revision != null) try problems.append(a, .{
        .kind = .incompatible,
        .field = .revision,
        .message = "the work tree or a revision, not both",
    });
    return q;
}

pub fn issuez_patch_threads(
    repo: ?*api.Repo,
    id: Str,
    ops: ?[*]const api.Op,
    n: usize,
    cancel: ?*api.Cancel,
    out: ?*?*api.Threads,
    err: ?*?*api.Error,
) callconv(.c) Code {
    const o = out orelse return rt.badArgument(err, "out is NULL");
    var c: Call = undefined;
    if (begin(repo, id, cancel, err, &c)) |code| return code;
    defer c.end();
    const a = c.arena();
    var problems: rt.Problems = .empty;
    const q = parseThreads(a, rt.sliceOf(api.Op, ops, n), &problems) catch return rt.oom(err);
    if (problems.items.len > 0) return rt.badOps(err, problems.items, "invalid options");
    const obj = threadsOf(&c, id.slice(), q) catch |e| return c.fail(err, e);
    o.* = @ptrCast(obj);
    return .ok;
}

fn threadsOf(c: *Call, id: []const u8, q: ThreadsQuery) !*ThreadsObj {
    const a = c.arena();
    const found = (try c.engine().find(a, id)) orelse return error.IssueDisappeared;
    const as: Drafts.Preview = if (q.drafts and found.patch != null)
        try Drafts.init(c.engine()).preview(a, id)
    else
        .{ .issue = found, .drafts = &.{} };
    var files: Files = .init(a, &c.session.backend);
    const placed: []const issuez.code.PlacedThread = if (found.patch) |*p| blk: {
        var bad = false;
        const named = oidArg(c, if (q.revision) |*r| r else null, &bad);
        if (bad) return error.NoSuchCommit;
        const now = p.latest();
        const head = named orelse if (now) |r| r.head else null;
        if (named) |oid| if (try c.patches().commitAt(a, oid) == null) return error.NoSuchCommit;
        const target: issuez.code.Target = if (q.work_tree) .work_tree else .{ .revision = .{
            .head = head orelse break :blk try unplaced(a, &as.issue),
            .base = if (p.revision(head.?)) |r| r.base else null,
        } };
        break :blk try files.threads(&as.issue, target, null);
    } else try unplaced(a, &as.issue);
    return rt.owned(ThreadsObj, makeThreads, .{ &as, placed, q.paths.items });
}

fn unplaced(a: Allocator, issue: *const Issue) Allocator.Error![]const issuez.code.PlacedThread {
    const all = try issuez.model.patch.threads(a, issue);
    const out = try a.alloc(issuez.code.PlacedThread, all.len);
    for (all, out) |t, *o| o.* = .{ .thread = t, .place = null };
    return out;
}

fn makeThreads(
    a: Allocator,
    as: *const Drafts.Preview,
    placed: []const issuez.code.PlacedThread,
    paths: []const []const u8,
) Allocator.Error!ThreadsObj {
    var out: std.ArrayList(ThreadObj) = .empty;
    for (placed) |x| {
        const issue = &as.issue;
        const root = issue.comments[x.thread.root];
        const at = if (x.place) |p| switch (p) {
            .at => |t| t,
            .outdated => null,
        } else null;
        if (paths.len > 0) {
            const on = if (at) |t| t.path else (root.anchor orelse continue).path;
            for (paths) |p| {
                if (std.mem.eql(u8, p, on)) break;
            } else continue;
        }
        const comments = try a.alloc(read.CommentObj, 1 + x.thread.replies.len);
        comments[0] = try commentOf(a, as, root);
        for (x.thread.replies, comments[1..]) |k, *o| o.* = try commentOf(a, as, issue.comments[k]);
        try out.append(a, .{
            .public = .{
                .resolved = x.thread.resolved,
                .outdated = x.place != null and at == null,
                .path = if (at) |t| try rt.dupeZ(a, t.path) else .{},
                .side = if (at) |t| @backingInt(rt.mirrored(api.Side, t.side)) else 0,
                .first_line = if (at) |t| if (t.lines) |l| l.first else 0 else 0,
                .last_line = if (at) |t| if (t.lines) |l| l.last else 0 else 0,
                .comment_count = comments.len,
            },
            .comments = comments.ptr,
        });
    }
    return .{ .arena = undefined, .items = out.items };
}

fn commentOf(
    a: Allocator,
    as: *const Drafts.Preview,
    c: issuez.model.issue.Comment,
) Allocator.Error!read.CommentObj {
    var out = try read.commentOf(a, as.issue, c);
    for (as.drafts) |d| {
        if (d.eql(c.oid)) out.public.draft = true;
    }
    return out;
}

const ThreadsReads = rt.Reads(api.Threads, ThreadsObj);
pub const issuez_threads_len = ThreadsReads.count("items");
pub const issuez_threads_at = ThreadsReads.publicAt("items");
pub const issuez_threads_free = ThreadsReads.free();

pub fn issuez_thread_comment_at(t: ?*const api.Thread, k: usize) callconv(.c) ?*const api.Comment {
    const p = t orelse return null;
    const obj: *const ThreadObj = @fieldParentPtr("public", p);
    return if (k < p.comment_count) &obj.comments.?[k].public else null;
}

// ─── Diffs ─────────────────────────────────────────────────────────────

const LineObj = api.DiffLine;
const HunkObj = extern struct { public: api.DiffHunk, lines: ?[*]const LineObj };
const FileObj = extern struct { public: api.DiffFile, hunks: ?[*]const HunkObj };

const DiffObj = struct {
    arena: *std.heap.ArenaAllocator,
    files: []const FileObj,
    too_long: bool,
};

pub fn parseDiff(a: Allocator, ops: []const api.Op, problems: *rt.Problems) !diff_mod.Options {
    var out: diff_mod.Options = .{};
    var paths: std.ArrayList([]const u8) = .empty;
    for (ops, 0..) |op, i| {
        const check: rt.OpCheck = .at(a, problems, i);
        if (try check.reserved(op)) continue;
        switch (@as(api.Opt, @fromBackingInt(@intCast(op.target)))) {
            .path => if (op.str.len == 0) {
                try check.add(.empty, "a path has a name");
            } else try paths.append(a, op.str.slice()),
            .context => if (op.num < 0 or op.num > review_fmt.max_line) {
                try check.add(.bad_format, "not a number of lines");
            } else {
                out.context = @intCast(op.num);
            },
            .hunks => out.hunks = op.num != 0,
            else => try check.add(.unknown_target, "not an option of issuez_diff_commits"),
        }
    }
    out.paths = paths.items;
    return out;
}

/// The commits are here, or git would say so in its words.
fn checkHere(c: *Call, commits: []const Oid) !void {
    for (commits) |oid|
        if (try c.patches().commitAt(c.arena(), oid) == null) return error.NoSuchCommit;
}

pub fn issuez_diff_commits(
    repo: ?*api.Repo,
    old: ?*const api.Oid,
    new: ?*const api.Oid,
    ops: ?[*]const api.Op,
    n: usize,
    cancel: ?*api.Cancel,
    out: ?*?*api.Diff,
    err: ?*?*api.Error,
) callconv(.c) Code {
    const o = out orelse return rt.badArgument(err, "out is NULL");
    var c = Call.begin(repo, cancel) catch |e| return rt.failError(err, e, .{});
    defer c.end();
    var bad = false;
    const from = oidArg(&c, old, &bad);
    const to = oidArg(&c, new, &bad);
    if (bad or to == null) return rt.badArgument(err, "not a commit ID");
    var problems: rt.Problems = .empty;
    const options = parseDiff(c.arena(), rt.sliceOf(api.Op, ops, n), &problems) catch
        return rt.oom(err);
    if (problems.items.len > 0) return rt.badOps(err, problems.items, "invalid options");
    const obj = diffOf(&c, from, to.?, options) catch |e| return c.fail(err, e);
    o.* = @ptrCast(obj);
    return .ok;
}

fn diffOf(c: *Call, old: ?Oid, new: Oid, options: diff_mod.Options) !*DiffObj {
    if (old) |oid| try checkHere(c, &.{oid});
    try checkHere(c, &.{new});
    const d = try c.session.backend.diffCommits(c.arena(), old, new, options);
    return rt.owned(DiffObj, makeDiff, .{d});
}

fn makeDiff(a: Allocator, d: diff_mod.Diff) Allocator.Error!DiffObj {
    const files = try a.alloc(FileObj, d.files.len);
    for (d.files, files) |f, *o| {
        const hunks = try a.alloc(HunkObj, f.hunks.len);
        for (f.hunks, hunks) |h, *ho| {
            const lines = try a.alloc(LineObj, h.lines.len);
            for (h.lines, lines) |l, *lo| lo.* = .{
                .kind = @backingInt(rt.mirrored(api.LineKind, l.kind)),
                .old_line = l.old,
                .new_line = l.new,
                .text = try rt.dupeZ(a, l.text),
                .no_newline = l.no_newline,
            };
            ho.* = .{ .lines = lines.ptr, .public = .{
                .old_start = h.old_start,
                .old_count = h.old_count,
                .new_start = h.new_start,
                .new_count = h.new_count,
                .section = try rt.dupeZ(a, h.section),
                .line_count = lines.len,
            } };
        }
        o.* = .{ .hunks = hunks.ptr, .public = .{
            .status = @backingInt(rt.mirrored(api.FileStatus, f.status)),
            .old_path = if (f.old) |s| try rt.dupeZ(a, s.path) else .{},
            .new_path = if (f.new) |s| try rt.dupeZ(a, s.path) else .{},
            .old_mode = if (f.old) |s| s.mode else 0,
            .new_mode = if (f.new) |s| s.mode else 0,
            .old_blob = if (f.old) |s| rt.oidOf(s.oid) else .{},
            .new_blob = if (f.new) |s| rt.oidOf(s.oid) else .{},
            .similarity = f.similarity,
            .binary = f.binary,
            .added = f.added,
            .deleted = f.deleted,
            .hunk_count = hunks.len,
        } };
    }
    return .{ .arena = undefined, .files = files, .too_long = d.too_long };
}

const DiffReads = rt.Reads(api.Diff, DiffObj);
pub const issuez_diff_too_long = DiffReads.field("too_long");
pub const issuez_diff_file_count = DiffReads.count("files");
pub const issuez_diff_file_at = DiffReads.publicAt("files");
pub const issuez_diff_free = DiffReads.free();

pub fn issuez_diff_file_hunk_at(
    f: ?*const api.DiffFile,
    k: usize,
) callconv(.c) ?*const api.DiffHunk {
    const p = f orelse return null;
    const obj: *const FileObj = @fieldParentPtr("public", p);
    return if (k < p.hunk_count) &obj.hunks.?[k].public else null;
}

pub fn issuez_diff_hunk_line_at(
    h: ?*const api.DiffHunk,
    k: usize,
) callconv(.c) ?*const api.DiffLine {
    const p = h orelse return null;
    const obj: *const HunkObj = @fieldParentPtr("public", p);
    return if (k < p.line_count) &obj.lines.?[k] else null;
}

const PairObj = extern struct { public: api.RangePair, lines: ?[*]const Str };

const RangeObj = struct {
    arena: *std.heap.ArenaAllocator,
    pairs: []const PairObj,
};

pub fn issuez_range_diff_commits(
    repo: ?*api.Repo,
    old_base: ?*const api.Oid,
    old_commit: ?*const api.Oid,
    new_base: ?*const api.Oid,
    new_commit: ?*const api.Oid,
    cancel: ?*api.Cancel,
    out: ?*?*api.RangeDiff,
    err: ?*?*api.Error,
) callconv(.c) Code {
    const o = out orelse return rt.badArgument(err, "out is NULL");
    var c = Call.begin(repo, cancel) catch |e| return rt.failError(err, e, .{});
    defer c.end();
    var ends: [4]Oid = undefined;
    for ([_]?*const api.Oid{ old_base, old_commit, new_base, new_commit }, &ends) |given, *e| {
        var bad = false;
        e.* = oidArg(&c, given, &bad) orelse return rt.badArgument(err, "not a commit ID");
    }
    const obj = rangeOf(&c, ends) catch |e| return c.fail(err, e);
    o.* = @ptrCast(obj);
    return .ok;
}

fn rangeOf(c: *Call, ends: [4]Oid) !*RangeObj {
    try checkHere(c, &ends);
    const r = try c.session.backend.rangeDiff(
        c.arena(),
        .{ .base = ends[0], .head = ends[1] },
        .{ .base = ends[2], .head = ends[3] },
    );
    return rt.owned(RangeObj, makeRange, .{r});
}

fn makeRange(a: Allocator, r: diff_mod.RangeDiff) Allocator.Error!RangeObj {
    const pairs = try a.alloc(PairObj, r.pairs.len);
    for (r.pairs, pairs) |p, *o| {
        const lines = try rt.strs(a, p.diff);
        o.* = .{ .lines = lines.ptr, .public = .{
            .change = @backingInt(rt.mirrored(api.CommitChange, p.change)),
            .old_commit = if (p.old) |x| rt.oidOf(x.oid) else .{},
            .new_commit = if (p.new) |x| rt.oidOf(x.oid) else .{},
            .subject = try rt.dupeZ(a, p.subject),
            .line_count = lines.len,
        } };
    }
    return .{ .arena = undefined, .pairs = pairs };
}

const RangeReads = rt.Reads(api.RangeDiff, RangeObj);
pub const issuez_range_diff_len = RangeReads.count("pairs");
pub const issuez_range_diff_at = RangeReads.publicAt("pairs");
pub const issuez_range_diff_free = RangeReads.free();

pub fn issuez_range_pair_line_at(p: ?*const api.RangePair, k: usize) callconv(.c) Str {
    const pair = p orelse return .{};
    const obj: *const PairObj = @fieldParentPtr("public", pair);
    return if (k < pair.line_count) obj.lines.?[k] else .{};
}

// ─── Reviews ───────────────────────────────────────────────────────────

/// What is wrong with a comment's fields, before the repository is asked.
fn badComment(x: *const api.ReviewComment) ?[]const u8 {
    if (rt.hasReserved(x.*)) return "a comment's reserved fields must be zero";
    if (std.mem.trim(u8, x.text.slice(), " \t\r\n").len == 0) return "a comment has a text";
    if (x.reply_to.len != 0 and x.path.len > 0)
        return "an answer is where the comment is: reply_to goes without path";
    if (x.path.len == 0 and (x.first_line != 0 or x.last_line != 0 or x.side != 0))
        return "lines and side need a path";
    if (x.path.len > 0 and !review_fmt.isPath(x.path.slice()))
        return "not a path from the top of the tree";
    if (x.side > @backingInt(api.Side.old)) return "not an issuez_side";
    const last = if (x.last_line == 0) x.first_line else x.last_line;
    if (last < x.first_line or last > review_fmt.max_line or (x.first_line == 0 and last != 0))
        return "not a range of lines";
    return null;
}

/// The comment as the library takes it, its lines looked up. `judged`: the
/// revision it is on when it names none.
fn draftOf(
    c: *Call,
    files: *Files,
    p: *const issuez.model.patch.Patch,
    judged: ?Oid,
    x: *const api.ReviewComment,
) !Drafts.Draft {
    var bad = false;
    const reply_to = oidArg(c, &x.reply_to, &bad);
    const named = oidArg(c, &x.revision, &bad);
    if (bad) return error.InvalidValue;
    var out: Drafts.Draft = .{ .text = x.text.slice(), .reply_to = reply_to };
    if (x.path.len == 0) return out;
    const head = named orelse judged orelse (p.latest() orelse return error.NoSuchRevision).head;
    const revision = p.revision(head) orelse return error.NoSuchRevision;
    out.anchor = try files.anchor(revision.head, revision.base, .{
        .path = x.path.slice(),
        .side = if (x.side == @backingInt(api.Side.old)) .old else .new,
        .lines = if (x.first_line == 0) null else .{
            .first = x.first_line,
            .last = if (x.last_line == 0) x.first_line else x.last_line,
        },
    });
    return out;
}

pub fn issuez_patch_review(
    repo: ?*api.Repo,
    id: Str,
    verdict: api.Verdict,
    comments: ?[*]const api.ReviewComment,
    n_comments: usize,
    ops: ?[*]const api.Op,
    n_ops: usize,
    actor: ?*const api.Actor,
    cancel: ?*api.Cancel,
    out: ?*?*api.Write,
    err: ?*?*api.Error,
) callconv(.c) Code {
    const o = out orelse return rt.badArgument(err, "out is NULL");
    const says: review_fmt.Verdict = switch (verdict) {
        .approve => .approve,
        .request_changes => .request_changes,
        .comment => .comment,
        else => return rt.badArgument(err, "not an issuez_verdict"),
    };
    const given = rt.sliceOf(api.ReviewComment, comments, n_comments);
    for (given) |*x| if (badComment(x)) |why| return rt.fail(err, .e_invalid_value, "{s}", .{why});
    var c: Call = undefined;
    if (begin(repo, id, cancel, err, &c)) |code| return code;
    defer c.end();
    var w: write.Begun = undefined;
    if (write.beginWrite(&c, &w, .patch_review, ops, n_ops, actor, err)) |code| return code;
    defer w.discard();
    const p = &w.plan;
    const ident = id.slice();
    const before, const did = submit(&c, ident, says, given, &w) catch |e|
        return write.writeFailed(&c, err, e, p, ident);
    c.retries = did.retries;
    c.skipped = false;
    const slot = w.receipt.?;
    return w.give(o, write.makeWrite(
        &c,
        slot,
        .issue,
        ident,
        before,
        did.tip,
        .comment,
        &.{},
        w.who,
    ));
}

fn submit(
    c: *Call,
    id: []const u8,
    verdict: review_fmt.Verdict,
    given: []const api.ReviewComment,
    w: *const write.Begun,
) !struct { Oid, issuez.Receipt } {
    const a = c.arena();
    const issue = (try c.engine().find(a, id)) orelse return error.IssueDisappeared;
    const p = &(issue.patch orelse return error.NotAPatch);
    const judged = if (w.plan.patch.revision) |r| r.commit else null;
    var files: Files = .init(a, &c.session.backend);
    const list = try a.alloc(Drafts.Draft, given.len);
    for (given, list) |*x, *d| d.* = try draftOf(c, &files, p, judged, x);
    const did = try Drafts.init(c.engine()).submit(a, id, .{
        .verdict = verdict,
        .revision = judged,
        .text = w.plan.comment,
        .comments = list,
        .drafts = w.plan.drafts,
        .author = w.author,
        .expect = w.plan.expect,
    }, .{});
    return .{ issue.tip, did };
}

pub fn issuez_patch_draft_add(
    repo: ?*api.Repo,
    id: Str,
    comment: ?*const api.ReviewComment,
    cancel: ?*api.Cancel,
    out: ?*api.Oid,
    err: ?*?*api.Error,
) callconv(.c) Code {
    const x = comment orelse return rt.badArgument(err, "comment is NULL");
    if (badComment(x)) |why| return rt.fail(err, .e_invalid_value, "{s}", .{why});
    var c: Call = undefined;
    if (begin(repo, id, cancel, err, &c)) |code| return code;
    defer c.end();
    const oid = addDraft(&c, id.slice(), x) catch |e| return c.fail(err, e);
    if (out) |o| o.* = rt.oidOf(oid);
    return .ok;
}

fn addDraft(c: *Call, id: []const u8, x: *const api.ReviewComment) !Oid {
    const a = c.arena();
    const issue = (try c.engine().find(a, id)) orelse return error.IssueDisappeared;
    const p = &(issue.patch orelse return error.NotAPatch);
    var files: Files = .init(a, &c.session.backend);
    const draft = try draftOf(c, &files, p, null, x);
    return Drafts.init(c.engine()).add(a, id, draft);
}

pub fn issuez_patch_draft_edit(
    repo: ?*api.Repo,
    id: Str,
    draft: ?*const api.Oid,
    text: Str,
    cancel: ?*api.Cancel,
    out: ?*api.Oid,
    err: ?*?*api.Error,
) callconv(.c) Code {
    var c: Call = undefined;
    if (begin(repo, id, cancel, err, &c)) |code| return code;
    defer c.end();
    var bad = false;
    const which = oidArg(&c, draft, &bad) orelse return rt.badArgument(err, "not a draft's ID");
    const oid = Drafts.init(c.engine()).edit(c.arena(), id.slice(), which, text.slice()) catch |e|
        return c.fail(err, e);
    if (out) |o| o.* = rt.oidOf(oid);
    return .ok;
}

pub fn issuez_patch_draft_remove(
    repo: ?*api.Repo,
    id: Str,
    draft: ?*const api.Oid,
    cancel: ?*api.Cancel,
    err: ?*?*api.Error,
) callconv(.c) Code {
    var c: Call = undefined;
    if (begin(repo, id, cancel, err, &c)) |code| return code;
    defer c.end();
    var bad = false;
    const which = oidArg(&c, draft, &bad);
    // A zero ID is a mistake, not all of them.
    if (bad or (draft != null and which == null)) return rt.badArgument(err, "not a draft's ID");
    Drafts.init(c.engine()).remove(c.arena(), id.slice(), which) catch |e| return c.fail(err, e);
    return .ok;
}

// ─── Merging ───────────────────────────────────────────────────────────

const PatchMerge = issuez.PatchMerge(repo_mod.Backend);
const model = issuez.model.patch;

const MergeObj = struct {
    arena: *std.heap.ArenaAllocator,
    info: api.MergeInfo,
    obstacles: []const api.Obstacle,
    conflicts: []const Str,
    closings: []const api.Closing,
};

/// What a merge or its preview has to say, before it is a handle.
const Said = struct {
    outcome: api.MergeOutcome,
    base: ?[]const u8 = null,
    revision: ?Oid = null,
    found: bool = false,
    conflicts_known: bool = true,
    obstacles: []const model.Obstacle = &.{},
    conflicts: []const []const u8 = &.{},
    closes: []const issuez.patches.Closing = &.{},
    merged: ?issuez.patch_merge.Merged = null,
    /// The patch's `Issue.author_ids`.
    author_ids: @FieldType(Issue, "author_ids") = &.{},
};

/// How many approvals: as the call says, or `.gitissuez`.
fn rulesOf(c: *Call, p: *const write.Plan) !issuez.patch_merge.RulesFrom {
    if (p.merge.required_approvals) |n| return .{ .exactly = .{ .required_approvals = n } };
    const cfg = try issuez.repo_config.load(repo_mod.Backend, c.arena(), &c.session.backend);
    return .{ .base_or = if (cfg) |x| x.patches.rules() else .{} };
}

pub fn issuez_patch_merge(
    repo: ?*api.Repo,
    id: Str,
    ops: ?[*]const api.Op,
    n: usize,
    actor: ?*const api.Actor,
    cancel: ?*api.Cancel,
    out: ?*?*api.Merge,
    err: ?*?*api.Error,
) callconv(.c) Code {
    const o = out orelse return rt.badArgument(err, "out is NULL");
    var c: Call = undefined;
    if (begin(repo, id, cancel, err, &c)) |code| return code;
    defer c.end();
    var w: write.Begun = undefined;
    if (write.beginWrite(&c, &w, .patch_merge, ops, n, actor, err)) |code| return code;
    defer w.discard();
    const obj = mergeOf(&c, id.slice(), &w) catch |e|
        return write.writeFailed(&c, err, e, &w.plan, id.slice());
    o.* = @ptrCast(obj);
    return .ok;
}

fn mergeOf(c: *Call, id: []const u8, w: *const write.Begun) !*MergeObj {
    const a = c.arena();
    const m = &w.plan.merge;
    const named = if (w.plan.patch.revision) |r| r.commit else null;
    const engine = c.engine();
    const merger: PatchMerge = .init(engine, c.repo.patch_remote);
    const outcome = try merger.merge(a, id, .{
        .strategy = m.strategy,
        .revision = named,
        .rules = try rulesOf(c, &w.plan),
        .force = m.force,
        .message = m.message,
        .delete_head = m.delete_head,
        .author = w.author,
    }, .{
        .author_id = c.author_id,
        .diagnostics = &c.diagnostics.?,
        .dry_run = m.dry_run,
    });
    var said: Said = switch (outcome) {
        .merged => |x| .{
            .outcome = if (m.dry_run) .ready else .merged,
            .base = x.base,
            .revision = x.revision,
            .found = x.found,
            .closes = x.closes,
            .merged = if (m.dry_run) null else x,
        },
        .refused => |x| .{ .outcome = .refused, .obstacles = x, .conflicts_known = false },
        .conflicts => |x| .{ .outcome = .conflicts, .conflicts = x },
        .superseded => |x| .{ .outcome = .superseded, .revision = x, .conflicts_known = false },
    };
    if (said.base == null) if (try c.engine().find(a, id)) |issue| {
        const p = issue.patch.?;
        said.base = p.base;
        said.author_ids = issue.author_ids;
        if (said.revision == null)
            said.revision = named orelse if (p.latest()) |r| r.head else null;
    };
    return rt.owned(MergeObj, makeMerge, .{said});
}

pub fn issuez_patch_merge_preview(
    repo: ?*api.Repo,
    id: Str,
    ops: ?[*]const api.Op,
    n: usize,
    cancel: ?*api.Cancel,
    out: ?*?*api.Merge,
    err: ?*?*api.Error,
) callconv(.c) Code {
    const o = out orelse return rt.badArgument(err, "out is NULL");
    var c: Call = undefined;
    if (begin(repo, id, cancel, err, &c)) |code| return code;
    defer c.end();
    var p: write.Plan = undefined;
    const slice = rt.sliceOf(api.Op, ops, n);
    const failed = write.checked(c.arena(), .patch_merge, slice, &.{}, &p, err) catch |e|
        return c.fail(err, e);
    if (failed) |code| return code;
    const obj = previewOf(&c, id.slice(), &p) catch |e|
        return write.writeFailed(&c, err, e, &p, id.slice());
    o.* = @ptrCast(obj);
    return .ok;
}

fn previewOf(c: *Call, id: []const u8, plan: *const write.Plan) !*MergeObj {
    const a = c.arena();
    const issue = (try c.engine().find(a, id)) orelse return error.IssueDisappeared;
    const p = &(issue.patch orelse return error.NotAPatch);
    const merger: PatchMerge = .init(c.engine(), c.repo.patch_remote);
    const seen = try merger.preview(a, id, try rulesOf(c, plan));
    var obstacles: std.ArrayList(model.Obstacle) = .empty;
    for (seen.obstacles) |x|
        if (!plan.merge.force or !x.canForce()) try obstacles.append(a, x);
    const conflicts = seen.conflicts orelse &.{};
    return rt.owned(MergeObj, makeMerge, .{Said{
        .outcome = if (obstacles.items.len > 0)
            .refused
        else if (conflicts.len > 0) .conflicts else .ready,
        .base = p.base,
        .revision = if (p.latest()) |r| r.head else null,
        .found = seen.contained,
        .conflicts_known = seen.conflicts != null,
        .obstacles = obstacles.items,
        .conflicts = conflicts,
        .closes = seen.closes,
        .author_ids = issue.author_ids,
    }});
}

fn makeMerge(a: Allocator, said: Said) Allocator.Error!MergeObj {
    const obstacles = try a.alloc(api.Obstacle, said.obstacles.len);
    for (said.obstacles, obstacles) |x, *o| {
        o.* = .{
            .kind = @backingInt(rt.mirrored(api.ObstacleKind, std.meta.activeTag(x))),
            .message = try rt.dupeZ(a, try std.fmt.allocPrint(a, "{f}", .{x})),
            .can_force = x.canForce(),
            .have = 0,
            .need = 0,
            .person = null,
            .review = .{},
            .blocker = .{},
        };
        switch (x) {
            .approvals => |k| {
                o.have = k.have;
                o.need = k.need;
            },
            .changes_requested => |r| {
                const uid = issuez.model.issue.authorIdAt(said.author_ids, r.commit);
                o.person = try rt.newPerson(a, r.author, uid);
                o.review = rt.oidOf(r.commit);
            },
            .blocked_by => |id| o.blocker = try rt.dupeZ(a, id),
            .done, .draft, .no_revision => {},
        }
    }
    const closings = try a.alloc(api.Closing, said.closes.len);
    for (said.closes, closings) |x, *o| o.* = .{
        .id = try rt.dupeZ(a, x.id),
        .title = if (x.result == .missing) .{} else try rt.dupeZ(a, x.title),
        .result = @backingInt(rt.mirrored(api.ClosingResult, std.meta.activeTag(x.result))),
        .message = if (x.result == .refused) try textOf(a, x.result.refused) else .{},
    };
    const m = said.merged;
    const head = if (m) |x| x.head_branch else null;
    const trouble = if (m) |x| x.trouble else null;
    return .{
        .arena = undefined,
        .info = .{
            .outcome = @backingInt(said.outcome),
            .revision = if (said.revision) |x| rt.oidOf(x) else .{},
            .commit = if (m) |x| rt.oidOf(x.by) else .{},
            .base = try rt.optZ(a, said.base),
            .found = said.found,
            .conflicts_known = said.conflicts_known,
            .local_base = if (m) |x| if (x.local) |l|
                @backingInt(rt.mirrored(api.BranchMove, l))
            else
                0 else 0,
            .head = if (head) |x| try rt.dupeZ(a, x.name) else .{},
            .head_remote = if (head) |x| if (x.remote) |r|
                @backingInt(rt.mirrored(api.BranchDelete, r))
            else
                0 else 0,
            .head_local = if (head) |x| @backingInt(rt.mirrored(api.BranchDelete, x.here)) else 0,
            .trouble = if (trouble) |e| @intCast(@backingInt(rt.codeOf(e))) else 0,
            .trouble_message = if (trouble) |e| try textOf(a, e) else .{},
        },
        .obstacles = obstacles,
        .conflicts = try rt.strs(a, said.conflicts),
        .closings = closings,
    };
}

fn textOf(a: Allocator, e: anyerror) Allocator.Error!Str {
    return rt.dupeZ(a, issuez.errors.describe(e) orelse @errorName(e));
}

const MergeReads = rt.Reads(api.Merge, MergeObj);
pub const issuez_merge_info_of = MergeReads.ref("info");
pub const issuez_merge_obstacle_count = MergeReads.count("obstacles");
pub const issuez_merge_obstacle_at = MergeReads.refAt("obstacles");
pub const issuez_merge_conflict_count = MergeReads.count("conflicts");
pub const issuez_merge_conflict_at = MergeReads.at("conflicts");
pub const issuez_merge_closing_count = MergeReads.count("closings");
pub const issuez_merge_closing_at = MergeReads.refAt("closings");
pub const issuez_merge_free = MergeReads.free();
