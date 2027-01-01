//! Patches: proposing, reading and reviewing them.

const std = @import("std");
const testing = std.testing;
const fixture = @import("fixture.zig");
const expect = @import("expect.zig");
const c = fixture.c;

const str = fixture.str;

fn person(email: []const u8) c.issuez_person {
    return .{ .name = .{}, .email = str(email), .user_id = .{} };
}

const bob: c.issuez_actor = .{
    .name = .{ .ptr = "Bob", .len = 3 },
    .email = .{ .ptr = "bob@example.invalid", .len = 19 },
    .user_id = .{},
    .at = null,
    .reserved = .{ 0, 0, 0, 0 },
};

/// A comment on lines `first` to `last` of a.txt.
fn onLines(text: []const u8, first: u32, last: u32) c.issuez_review_comment {
    var out = std.mem.zeroes(c.issuez_review_comment);
    out.text = str(text);
    out.path = str("a.txt");
    out.first_line = first;
    out.last_line = last;
    return out;
}

/// Code on `main` and a branch `fix` of it.
const Code = struct {
    r: fixture.Repo,
    base: c.issuez_oid,
    fix: c.issuez_oid,

    fn init(options: fixture.Options) !Code {
        var x: Code = undefined;
        x.r = try .init(options);
        errdefer x.r.deinit();
        _ = try x.r.git(&.{ "checkout", "-q", "-b", "main" });
        x.base = try x.commit("Start", "one\ntwo\nthree\n");
        _ = try x.r.git(&.{ "checkout", "-q", "-b", "fix" });
        x.fix = try x.commit("Shout", "one\nTWO\nthree\n");
        return x;
    }

    /// `a.txt` with this text, on the branch checked out.
    fn commit(x: *Code, message: []const u8, text: []const u8) !c.issuez_oid {
        const path = try std.fs.path.join(x.r.arena(), &.{ x.r.path, "a.txt" });
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = text });
        _ = try x.r.git(&.{ "add", "a.txt" });
        _ = try x.r.git(&.{ "commit", "-q", "-m", message });
        return x.at("HEAD");
    }

    fn at(x: *Code, name: []const u8) !c.issuez_oid {
        return fixture.oidParse(try x.r.git(&.{ "rev-parse", name }));
    }

    /// A review by Bob; the receipt's commit.
    fn review(
        x: *Code,
        id: c.issuez_str,
        verdict: c.issuez_verdict,
        comments: []const c.issuez_review_comment,
        ops: []const c.issuez_op,
    ) !c.issuez_oid {
        var w: ?*c.issuez_write = null;
        var err: ?*c.issuez_error = null;
        const got = c.issuez_patch_review(
            x.r.handle,
            id,
            verdict,
            comments.ptr,
            comments.len,
            ops.ptr,
            ops.len,
            &bob,
            null,
            &w,
            &err,
        );
        return (try fixture.wrote(got, w, err, "review")).commit;
    }

    fn reviewRefused(
        x: *Code,
        id: c.issuez_str,
        want: c.issuez_code,
        verdict: c.issuez_verdict,
        comments: []const c.issuez_review_comment,
        ops: []const c.issuez_op,
    ) !void {
        var w: ?*c.issuez_write = null;
        var err: ?*c.issuez_error = null;
        defer c.issuez_error_free(err);
        const h = x.r.handle;
        const n = comments.len;
        const o = ops.ptr;
        const before = try fixture.load(h, id);
        defer c.issuez_issue_free(before);
        const got = c.issuez_patch_review(
            h,
            id,
            verdict,
            comments.ptr,
            n,
            o,
            ops.len,
            &bob,
            null,
            &w,
            &err,
        );
        try expect.code(want, got, err);
        try testing.expect(w == null);
        // All of it or nothing.
        const after = try fixture.load(h, id);
        defer c.issuez_issue_free(after);
        try testing.expect(fixture.oidEql(
            c.issuez_issue_info_of(before).*.tip,
            c.issuez_issue_info_of(after).*.tip,
        ));
    }

    fn threads(x: *Code, id: c.issuez_str, ops: []const c.issuez_op) !*c.issuez_threads {
        var out: ?*c.issuez_threads = null;
        var err: ?*c.issuez_error = null;
        defer c.issuez_error_free(err);
        const got = c.issuez_patch_threads(x.r.handle, id, ops.ptr, ops.len, null, &out, &err);
        try expect.code(c.ISSUEZ_OK, got, err);
        return out.?;
    }

    fn propose(x: *Code) !fixture.Created {
        return fixture.create(x.r.handle, &.{
            c.issuez_set_title(str("Shout")),
            c.issuez_set_base(str("main")),
            c.issuez_set_head(str("fix")),
            c.issuez_add_reviewer(person("bob@example.invalid")),
        });
    }
};

fn refused(
    x: *Code,
    id: ?c.issuez_str,
    want: c.issuez_code,
    field: c_uint,
    ops: []const c.issuez_op,
) !void {
    var w: ?*c.issuez_write = null;
    var err: ?*c.issuez_error = null;
    defer c.issuez_error_free(err);
    const h = x.r.handle;
    const got = if (id) |i|
        c.issuez_issue_update(h, i, ops.ptr, ops.len, &fixture.ada, null, &w, &err)
    else
        c.issuez_issue_create(h, ops.ptr, ops.len, &fixture.ada, null, &w, &err);
    try expect.code(want, got, err);
    const problems = c.issuez_error_problems(err);
    if (field == 0) return;
    const first = c.issuez_problems_at(problems, 0).*;
    try testing.expectEqual(field, first.field);
    // The op it came from, when it came from one.
    const from: i64 = for (ops, 0..) |op, i| {
        if (op.target == field) break @intCast(i);
    } else -1;
    try testing.expectEqual(from, first.op_index);
}

// covers: issuez_issue_patch, issuez_issue_revision_count, issuez_issue_revision_at
// covers: issuez_issue_reviewer_count, issuez_issue_reviewer_at, issuez_issue_closes_count
// covers: issuez_issue_closes_at, issuez_set_head, issuez_set_draft, issuez_add_reviewer
// covers: issuez_add_closes, issuez_q_patches, issuez_q_review_requested
test "issuez_set_base: a create with it proposes a branch" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    const bug = try fixture.titled(h, "Too quiet");
    const made = try fixture.create(h, &.{
        c.issuez_set_title(str("Shout")),
        c.issuez_set_base(str("main")),
        c.issuez_set_head(str("fix")),
        c.issuez_set_draft(true),
        c.issuez_add_reviewer(person("bob@example.invalid")),
        c.issuez_add_closes(bug.idStr()),
    });
    {
        const i = try fixture.load(h, made.idStr());
        defer c.issuez_issue_free(i);
        const kind: c_uint = c.ISSUEZ_KIND_PATCH;
        try testing.expectEqual(kind, c.issuez_issue_info_of(i).*.kind);
        // Its own fields, not a host's.
        try testing.expectEqual(0, c.issuez_issue_extra_count(i));
        const p = c.issuez_issue_patch(i).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_PATCH_DRAFT), p.status);
        try expect.str("main", p.base);
        try expect.str("fix", p.head);
        try testing.expectEqual(1, p.current);
        try testing.expectEqual(0, p.merged_revision.len);
        try testing.expectEqual(1, c.issuez_issue_revision_count(i));
        const r = c.issuez_issue_revision_at(i, 0).*;
        try testing.expect(fixture.oidEql(r.commit, x.fix) and fixture.oidEql(r.base, x.base));
        try testing.expect(fixture.oidEql(r.recorded_in, made.tip));
        try expect.str("Ada", r.author.*.name);
        try testing.expect(c.issuez_issue_revision_at(i, 1) == null);
        try testing.expectEqual(1, c.issuez_issue_reviewer_count(i));
        try expect.str("bob@example.invalid", c.issuez_issue_reviewer_at(i, 0).*.email);
        try testing.expectEqual(1, c.issuez_issue_closes_count(i));
        try expect.str(bug.idSlice(), c.issuez_issue_closes_at(i, 0));
        try testing.expectEqual(0, c.issuez_issue_review_count(i));
    }
    {
        const i = try fixture.load(h, bug.idStr());
        defer c.issuez_issue_free(i);
        const kind: c_uint = c.ISSUEZ_KIND_ISSUE;
        try testing.expectEqual(kind, c.issuez_issue_info_of(i).*.kind);
        try testing.expect(c.issuez_issue_patch(i) == null);
        try testing.expectEqual(0, c.issuez_issue_revision_count(i));
    }
    // Queries have it only when asked.
    try testing.expectEqual(1, try fixture.queryCount(h, &.{}));
    try testing.expectEqual(1, try fixture.queryCount(h, &.{c.issuez_q_patches(1)}));
    try testing.expectEqual(2, try fixture.queryCount(h, &.{c.issuez_q_patches(-1)}));
    for ([_][]const u8{ "bob@example.invalid", "ada@example.invalid" }, 0..) |who, k| {
        const n = try fixture.queryCount(h, &.{
            c.issuez_q_patches(1),
            c.issuez_q_review_requested(str(who)),
        });
        try testing.expectEqual(1 - k, n);
        // Only patches have reviewers, so nobody has to ask for both.
        const ask = c.issuez_q_review_requested(str(who));
        try testing.expectEqual(1 - k, try fixture.queryCount(h, &.{ask}));
        try testing.expectEqual(0, try fixture.queryCount(h, &.{ ask, c.issuez_q_patches(0) }));
    }

    const base = c.issuez_set_base(str("main"));
    const title = c.issuez_set_title(str("x"));
    const head = c.issuez_set_head(str("fix"));
    const invalid: c.issuez_code = c.ISSUEZ_E_INVALID_VALUE;
    try refused(&x, null, invalid, c.ISSUEZ_FIELD_BASE, &.{ title, head });
    try refused(&x, null, invalid, c.ISSUEZ_FIELD_REVISION, &.{ title, base });
    try refused(&x, null, invalid, c.ISSUEZ_FIELD_HEAD, &.{
        title, base, c.issuez_set_head(str("no branch..")),
    });
    try refused(&x, null, c.ISSUEZ_E_NOT_FOUND, 0, &.{
        title, c.issuez_set_base(str("gone")), head,
    });
    try refused(&x, null, c.ISSUEZ_E_GUARD, c.ISSUEZ_FIELD_REVISION, &.{
        title, base, c.issuez_set_revision(x.base),
    });
    try refused(&x, null, invalid, c.ISSUEZ_FIELD_CLOSES, &.{
        title, base, head, c.issuez_add_closes(str("7")),
    });
}

// covers: issuez_remove_reviewer, issuez_remove_closes, issuez_clear_head
test "issuez_set_revision: an update records what is proposed now" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    const made = try x.propose();
    const bug = try fixture.titled(h, "Too quiet");
    const now = std.mem.zeroes(c.issuez_oid);

    // What the branch has already.
    try testing.expect(fixture.oidEql(
        made.tip,
        try fixture.update(h, made.idStr(), &.{c.issuez_set_revision(now)}),
    ));
    const more = try x.commit("Louder", "one\nTWO!\nthree\n");
    _ = try fixture.update(h, made.idStr(), &.{
        c.issuez_set_revision(now),
        c.issuez_set_comment(str("Handles that too")),
        c.issuez_add_label(str("loud")),
        c.issuez_add_closes(bug.idStr()),
        c.issuez_remove_reviewer(person("bob@example.invalid")),
    });
    // Back to the first, by its ID, and without a branch.
    _ = try fixture.update(h, made.idStr(), &.{
        c.issuez_set_revision(x.fix),
        c.issuez_clear_head(),
        c.issuez_remove_closes(bug.idStr()),
    });
    _ = try x.r.git(&.{ "branch", "dev", "main" });
    // Another base: recorded with its merge base.
    _ = try fixture.update(h, made.idStr(), &.{c.issuez_set_base(str("dev"))});
    {
        const i = try fixture.load(h, made.idStr());
        defer c.issuez_issue_free(i);
        const p = c.issuez_issue_patch(i).*;
        try expect.str("dev", p.base);
        try testing.expect(p.head.ptr == null);
        try testing.expectEqual(1, p.current);
        try testing.expectEqual(2, c.issuez_issue_revision_count(i));
        try testing.expect(fixture.oidEql(c.issuez_issue_revision_at(i, 1).*.commit, more));
        try testing.expectEqual(0, c.issuez_issue_reviewer_count(i));
        try testing.expectEqual(0, c.issuez_issue_closes_count(i));
        try testing.expect(fixture.hasLabel(i, "loud"));
        // The timeline names the fields.
        var seen: usize = 0;
        for (0..c.issuez_issue_timeline_count(i)) |k| {
            const e = c.issuez_issue_timeline_at(i, k);
            for (0..e.*.change_count) |n| {
                const ch = c.issuez_entry_change_at(e, n).*;
                if (ch.field != c.ISSUEZ_FIELD_REVIEWERS or ch.op != c.ISSUEZ_OP_REMOVE) continue;
                try expect.str("bob@example.invalid", ch.old_person.*.email);
                seen += 1;
            }
        }
        try testing.expectEqual(1, seen);
    }
    // Its branch is unknown now; an issue is no patch.
    try refused(&x, made.idStr(), c.ISSUEZ_E_NOT_FOUND, 0, &.{c.issuez_set_revision(now)});
    try refused(&x, bug.idStr(), c.ISSUEZ_E_INVALID_VALUE, 0, &.{c.issuez_set_draft(true)});
    try refused(&x, bug.idStr(), c.ISSUEZ_E_INVALID_VALUE, 0, &.{c.issuez_set_base(str("main"))});
    _ = try fixture.update(h, made.idStr(), &.{c.issuez_set_state(str("closed"))});
    try refused(&x, made.idStr(), c.ISSUEZ_E_GUARD, c.ISSUEZ_FIELD_REVISION, &.{
        c.issuez_set_revision(more),
    });
}

// covers: issuez_resolve_thread, issuez_unresolve_thread
test "issuez_reply_to: comments make threads, which are settled" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    // On an issue as on a patch.
    const made = try fixture.titled(h, "Talk");
    const asked = try fixture.comment(h, made.idStr(), "Why?");
    const text = c.issuez_set_comment(str("Because"));
    const answer = try fixture.update(h, made.idStr(), &.{ text, c.issuez_reply_to(asked.commit) });
    _ = try fixture.update(h, made.idStr(), &.{c.issuez_resolve_thread(answer)});
    {
        const i = try fixture.load(h, made.idStr());
        defer c.issuez_issue_free(i);
        const root = fixture.findComment(i, asked.commit).?;
        try testing.expect(root.*.resolved and root.*.reply_to.len == 0);
        const reply = fixture.findComment(i, answer).?;
        try testing.expect(fixture.oidEql(reply.*.reply_to, asked.commit));
        try testing.expect(reply.*.anchor == null and reply.*.verdict == 0 and !reply.*.draft);
    }
    _ = try fixture.update(h, made.idStr(), &.{c.issuez_unresolve_thread(asked.commit)});
    {
        const i = try fixture.load(h, made.idStr());
        defer c.issuez_issue_free(i);
        try testing.expect(!fixture.findComment(i, asked.commit).?.*.resolved);
    }
    const invalid: c.issuez_code = c.ISSUEZ_E_INVALID_VALUE;
    const reply_to = c.issuez_reply_to(asked.commit);
    try refused(&x, made.idStr(), invalid, c.ISSUEZ_FIELD_COMMENT, &.{reply_to});
    try refused(&x, made.idStr(), invalid, 0, &.{ text, c.issuez_resolve_thread(answer) });
    try refused(&x, made.idStr(), c.ISSUEZ_E_NOT_FOUND, 0, &.{ text, c.issuez_reply_to(x.fix) });
}

test "issuez_opt_patch_remote: the base is the remote's, as last fetched" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const made = try x.propose();
    _ = made;
    // There `main` has the fix already; here it doesn't.
    _ = try x.r.git(&.{ "update-ref", "refs/remotes/origin/main", "fix" });
    const h = try x.r.open(&.{c.issuez_opt_patch_remote(str("origin"))});
    defer c.issuez_repo_close(h);
    const ops = [_]c.issuez_op{
        c.issuez_set_title(str("Shout")),
        c.issuez_set_base(str("main")),
        c.issuez_set_head(str("fix")),
    };
    var w: ?*c.issuez_write = null;
    var err: ?*c.issuez_error = null;
    defer c.issuez_error_free(err);
    const got = c.issuez_issue_create(h, &ops, ops.len, &fixture.ada, null, &w, &err);
    try expect.code(c.ISSUEZ_E_GUARD, got, err);
}

// covers: issuez_issue_review_count, issuez_issue_review_at, issuez_threads_len
// covers: issuez_threads_at, issuez_threads_free, issuez_thread_comment_at
// covers: issuez_patch_threads, issuez_opt_path, issuez_opt_work_tree
test "issuez_patch_review: a verdict and comments on lines, which are followed" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    const made = try x.propose();
    const id = made.idStr();
    var old = onLines("Why was it quiet?", 2, 0);
    old.side = c.ISSUEZ_SIDE_OLD;
    const said = try x.review(id, c.ISSUEZ_VERDICT_REQUEST_CHANGES, &.{
        onLines("Too loud", 2, 3), old,
    }, &.{c.issuez_set_comment(str("Nearly"))});
    {
        const i = try fixture.load(h, id);
        defer c.issuez_issue_free(i);
        try testing.expectEqual(1, c.issuez_issue_review_count(i));
        const r = c.issuez_issue_review_at(i, 0).*;
        try testing.expect(fixture.oidEql(r.comment, said) and fixture.oidEql(r.revision, x.fix));
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_VERDICT_REQUEST_CHANGES), r.verdict);
        try testing.expect(r.counts);
        try expect.str("bob@example.invalid", r.author.*.email);
        try testing.expect(c.issuez_issue_review_at(i, 1) == null);
        try testing.expectEqual(3, c.issuez_issue_comment_count(i));
    }
    // Comments alone are no review; one of them answers.
    const root = blk: {
        const t = try x.threads(id, &.{c.issuez_opt_path(str("a.txt"))});
        defer c.issuez_threads_free(t);
        try testing.expectEqual(2, c.issuez_threads_len(t));
        const first = c.issuez_threads_at(t, 0);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_SIDE_NEW), first.*.side);
        try testing.expectEqual(2, first.*.first_line);
        try testing.expectEqual(3, first.*.last_line);
        try testing.expect(!first.*.resolved and !first.*.outdated);
        const second = c.issuez_threads_at(t, 1);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_SIDE_OLD), second.*.side);
        try testing.expectEqual(2, second.*.last_line);
        try testing.expect(c.issuez_threads_at(t, 2) == null);
        const root = c.issuez_thread_comment_at(first, 0).*;
        try expect.str("Too loud", root.text);
        try expect.str("a.txt", root.anchor.*.path);
        break :blk root.id;
    };
    var answer = std.mem.zeroes(c.issuez_review_comment);
    answer.text = str("By much");
    answer.reply_to = root;
    _ = try x.review(id, c.ISSUEZ_VERDICT_COMMENT, &.{answer}, &.{});

    // Two lines above it and another line changed: it moves.
    _ = try x.commit("Number", "zero\nhalf\none\nTWO\nthree\n");
    _ = try fixture.update(h, id, &.{c.issuez_set_revision(std.mem.zeroes(c.issuez_oid))});
    {
        const t = try x.threads(id, &.{});
        defer c.issuez_threads_free(t);
        const first = c.issuez_threads_at(t, 0);
        try testing.expectEqual(4, first.*.first_line);
        try testing.expectEqual(2, first.*.comment_count);
        try expect.str("By much", c.issuez_thread_comment_at(first, 1).*.text);
        try testing.expect(c.issuez_thread_comment_at(first, 2) == null);
        // The summary is a thread of its own, on no file.
        try testing.expectEqual(3, c.issuez_threads_len(t));
    }
    // Where it was; and on another path there is none.
    {
        const t = try x.threads(id, &.{c.issuez_set_revision(x.fix)});
        defer c.issuez_threads_free(t);
        try testing.expectEqual(2, c.issuez_threads_at(t, 0).*.first_line);
        const none = try x.threads(id, &.{c.issuez_opt_path(str("b.txt"))});
        defer c.issuez_threads_free(none);
        try testing.expectEqual(0, c.issuez_threads_len(none));
    }
    // The work tree, not committed: its line is gone.
    const path = try std.fs.path.join(x.r.arena(), &.{ x.r.path, "a.txt" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = "one\nsix\n" });
    {
        const t = try x.threads(id, &.{c.issuez_opt_work_tree(true)});
        defer c.issuez_threads_free(t);
        const first = c.issuez_threads_at(t, 0);
        try testing.expect(first.*.outdated and first.*.path.ptr == null);
        try testing.expectEqual(0, first.*.first_line);
    }

    // The first revision can still be judged, which doesn't count for this one.
    _ = try x.review(id, c.ISSUEZ_VERDICT_APPROVE, &.{}, &.{c.issuez_set_revision(x.fix)});
    const i = try fixture.load(h, id);
    defer c.issuez_issue_free(i);
    try testing.expectEqual(2, c.issuez_issue_review_count(i));
    try testing.expect(!c.issuez_issue_review_at(i, 1).*.counts);

    const bug = try fixture.titled(h, "Too quiet");
    _ = try fixture.comment(h, bug.idStr(), "Yes");
    const t = try x.threads(bug.idStr(), &.{});
    defer c.issuez_threads_free(t);
    try testing.expectEqual(1, c.issuez_threads_len(t));
    try testing.expect(!c.issuez_threads_at(t, 0).*.outdated);
}

test "issuez_patch_review: what it refuses, and then writes nothing" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const made = try x.propose();
    const id = made.idStr();
    const invalid: c.issuez_code = c.ISSUEZ_E_INVALID_VALUE;
    const not_found: c.issuez_code = c.ISSUEZ_E_NOT_FOUND;
    const comment: c.issuez_verdict = c.ISSUEZ_VERDICT_COMMENT;
    const fine = onLines("Fine", 1, 1);
    const ok = [_]c.issuez_review_comment{fine};

    try x.reviewRefused(id, c.ISSUEZ_E_INVALID_ARGUMENT, 9, &ok, &.{});
    try x.reviewRefused(id, invalid, comment, &.{}, &.{});
    try x.reviewRefused(id, invalid, comment, &.{ fine, onLines(" ", 1, 1) }, &.{});
    try x.reviewRefused(id, invalid, comment, &.{ fine, onLines("x", 3, 2) }, &.{});
    try x.reviewRefused(id, invalid, comment, &.{ fine, onLines("x", 0, 2) }, &.{});
    try x.reviewRefused(id, invalid, comment, &.{ fine, onLines("x", 2, 99) }, &.{});
    var odd = fine;
    odd.path = str("gone.txt");
    try x.reviewRefused(id, invalid, comment, &.{ fine, odd }, &.{});
    odd.path = str("../a.txt");
    try x.reviewRefused(id, invalid, comment, &.{odd}, &.{});
    odd.path = .{};
    try x.reviewRefused(id, invalid, comment, &.{odd}, &.{});
    odd = fine;
    odd.reply_to = made.tip;
    try x.reviewRefused(id, invalid, comment, &.{odd}, &.{});
    odd = fine;
    odd.reserved[1] = 1;
    try x.reviewRefused(id, invalid, comment, &.{odd}, &.{});
    odd = fine;
    odd.side = 3;
    try x.reviewRefused(id, invalid, comment, &.{odd}, &.{});
    odd = fine;
    odd.revision = x.base;
    try x.reviewRefused(id, not_found, comment, &.{odd}, &.{});
    var answer = std.mem.zeroes(c.issuez_review_comment);
    answer.text = str("To what?");
    answer.reply_to = x.fix;
    try x.reviewRefused(id, not_found, comment, &.{ fine, answer }, &.{});

    const approve: c.issuez_verdict = c.ISSUEZ_VERDICT_APPROVE;
    const other = c.issuez_set_revision(x.base);
    try x.reviewRefused(id, not_found, approve, &.{}, &.{other});
    try x.reviewRefused(id, c.ISSUEZ_E_VERSION_MISMATCH, approve, &ok, &.{c.issuez_expect(x.fix)});
    const title = c.issuez_set_title(str("x"));
    try x.reviewRefused(id, invalid, approve, &.{}, &.{title});
    const bug = try fixture.titled(x.r.handle, "Too quiet");
    try x.reviewRefused(bug.idStr(), invalid, approve, &.{}, &.{});
}

// covers: issuez_patch_draft_edit, issuez_patch_draft_remove, issuez_opt_drafts
test "issuez_patch_draft_add: comments kept here until a review submits them" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    const made = try x.propose();
    const id = made.idStr();
    var err: ?*c.issuez_error = null;
    defer c.issuez_error_free(err);
    var first: c.issuez_oid = undefined;
    var second: c.issuez_oid = undefined;
    const loud = onLines("Too loud", 2, 2);
    const ok: c.issuez_code = c.ISSUEZ_OK;
    try expect.code(ok, c.issuez_patch_draft_add(h, id, &loud, null, &first, &err), err);
    const file = onLines("And no title", 0, 0);
    try expect.code(ok, c.issuez_patch_draft_add(h, id, &file, null, &second, &err), err);
    const softer = str("Too loud?");
    try expect.code(ok, c.issuez_patch_draft_edit(h, id, &first, softer, null, &first, &err), err);

    const show = [_]c.issuez_op{c.issuez_opt_drafts(true)};
    {
        // Only who asks sees them; the patch has none.
        const t = try x.threads(id, &.{});
        defer c.issuez_threads_free(t);
        try testing.expectEqual(0, c.issuez_threads_len(t));
        const with = try x.threads(id, &show);
        defer c.issuez_threads_free(with);
        try testing.expectEqual(2, c.issuez_threads_len(with));
        const d = c.issuez_thread_comment_at(c.issuez_threads_at(with, 0), 0).*;
        try testing.expect(d.draft);
        try expect.str("Too loud?", d.text);
        try testing.expect(fixture.oidEql(d.id, first));
    }
    const gone = c.issuez_patch_draft_remove(h, id, &x.fix, null, &err);
    try expect.code(c.ISSUEZ_E_NOT_FOUND, gone, err);
    c.issuez_error_free(err);
    err = null;
    const zero = std.mem.zeroes(c.issuez_oid);
    const none = c.issuez_patch_draft_remove(h, id, &zero, null, &err);
    try expect.code(c.ISSUEZ_E_INVALID_ARGUMENT, none, err);
    c.issuez_error_free(err);
    err = null;
    // Another one's ID may have changed with the edit: by what is listed.
    {
        const with = try x.threads(id, &show);
        defer c.issuez_threads_free(with);
        const d = c.issuez_thread_comment_at(c.issuez_threads_at(with, 1), 0).*;
        try expect.code(ok, c.issuez_patch_draft_remove(h, id, &d.id, null, &err), err);
    }

    // A review leaves them alone unless told.
    _ = try x.review(id, c.ISSUEZ_VERDICT_COMMENT, &.{}, &.{c.issuez_set_comment(str("Hm"))});
    _ = try x.review(id, c.ISSUEZ_VERDICT_APPROVE, &.{onLines("Here too", 1, 1)}, &show);
    {
        const t = try x.threads(id, &show);
        defer c.issuez_threads_free(t);
        var on_file: usize = 0;
        for (0..c.issuez_threads_len(t)) |k| {
            const one = c.issuez_threads_at(t, k);
            try testing.expect(!c.issuez_thread_comment_at(one, 0).*.draft);
            if (one.*.path.len > 0) on_file += 1;
        }
        try testing.expectEqual(2, on_file);
    }
    try expect.code(ok, c.issuez_patch_draft_add(h, id, &loud, null, null, &err), err);
    try expect.code(ok, c.issuez_patch_draft_remove(h, id, null, null, &err), err);
    const t = try x.threads(id, &show);
    defer c.issuez_threads_free(t);
    for (0..c.issuez_threads_len(t)) |k|
        try testing.expect(!c.issuez_thread_comment_at(c.issuez_threads_at(t, k), 0).*.draft);
}

// covers: issuez_diff_too_long, issuez_diff_file_count, issuez_diff_file_at, issuez_diff_free
// covers: issuez_diff_file_hunk_at, issuez_diff_hunk_line_at, issuez_opt_context
// covers: issuez_opt_hunks
test "issuez_diff_commits: files, hunks and lines" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    _ = try x.r.git(&.{ "mv", "a.txt", "b.txt" });
    _ = try x.r.git(&.{ "commit", "-q", "-m", "Move" });
    const moved = try x.at("HEAD");
    var err: ?*c.issuez_error = null;
    defer c.issuez_error_free(err);
    var d: ?*c.issuez_diff = null;
    const ok: c.issuez_code = c.ISSUEZ_OK;
    {
        const ops = [_]c.issuez_op{c.issuez_opt_context(0)};
        const got = c.issuez_diff_commits(h, &x.base, &x.fix, &ops, ops.len, null, &d, &err);
        try expect.code(ok, got, err);
        defer c.issuez_diff_free(d);
        try testing.expect(!c.issuez_diff_too_long(d));
        try testing.expectEqual(1, c.issuez_diff_file_count(d));
        const f = c.issuez_diff_file_at(d, 0);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_FILE_MODIFIED), f.*.status);
        try expect.str("a.txt", f.*.new_path);
        try testing.expectEqual(0o100644, f.*.old_mode);
        try testing.expect(f.*.added == 1 and f.*.deleted == 1 and f.*.hunk_count == 1);
        const hunk = c.issuez_diff_file_hunk_at(f, 0);
        try testing.expect(c.issuez_diff_file_hunk_at(f, 1) == null);
        try testing.expectEqual(2, hunk.*.new_start);
        try testing.expectEqual(2, hunk.*.line_count);
        const gone = c.issuez_diff_hunk_line_at(hunk, 0).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_LINE_DELETED), gone.kind);
        try testing.expect(gone.old_line == 2 and gone.new_line == 0);
        const new = c.issuez_diff_hunk_line_at(hunk, 1).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_LINE_ADDED), new.kind);
        try expect.str("TWO", new.text);
        try testing.expect(c.issuez_diff_hunk_line_at(hunk, 2) == null);
    }
    {
        const ops = [_]c.issuez_op{c.issuez_opt_hunks(false)};
        const got = c.issuez_diff_commits(h, &x.base, &moved, &ops, ops.len, null, &d, &err);
        try expect.code(ok, got, err);
        defer c.issuez_diff_free(d);
        const f = c.issuez_diff_file_at(d, 0).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_FILE_RENAMED), f.status);
        try expect.str("a.txt", f.old_path);
        try expect.str("b.txt", f.new_path);
        try testing.expect(f.similarity >= 50 and f.hunk_count == 0);
    }
    {
        // All of it, and only one path of it.
        const ops = [_]c.issuez_op{c.issuez_opt_path(str("c.txt"))};
        try expect.code(ok, c.issuez_diff_commits(h, null, &moved, null, 0, null, &d, &err), err);
        const f = c.issuez_diff_file_at(d, 0).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_FILE_ADDED), f.status);
        try testing.expect(f.old_path.ptr == null and f.old_blob.len == 0);
        c.issuez_diff_free(d);
        const got = c.issuez_diff_commits(h, null, &moved, &ops, ops.len, null, &d, &err);
        try expect.code(ok, got, err);
        defer c.issuez_diff_free(d);
        try testing.expectEqual(0, c.issuez_diff_file_count(d));
    }
    d = null;
    var absent = x.fix;
    absent.bytes[0] ^= 0xff;
    const lost = c.issuez_diff_commits(h, &absent, &x.fix, null, 0, null, &d, &err);
    try expect.code(c.ISSUEZ_E_NOT_FOUND, lost, err);
    c.issuez_error_free(err);
    err = null;
    const bad = [_]c.issuez_op{ c.issuez_opt_context(-1), c.issuez_opt_path(.{}) };
    const got = c.issuez_diff_commits(h, null, &moved, &bad, bad.len, null, &d, &err);
    try expect.code(c.ISSUEZ_E_INVALID_VALUE, got, err);
    try testing.expectEqual(2, c.issuez_problems_len(c.issuez_error_problems(err)));
    try testing.expect(d == null);
}

// covers: issuez_range_diff_len, issuez_range_diff_at, issuez_range_pair_line_at
// covers: issuez_range_diff_free
test "issuez_range_diff_commits: a commit amended, and one more" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    const text = "one\nTWO\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n";
    const before = try x.commit("Count on", text);
    _ = try x.r.git(&.{ "checkout", "-q", "-b", "again", "HEAD~1" });
    const amended = try x.commit("Count on\n\nTo ten.", text);
    const more = try x.commit("Count back", "ten\nnine\n");
    var err: ?*c.issuez_error = null;
    defer c.issuez_error_free(err);
    var d: ?*c.issuez_range_diff = null;
    const b = &x.base;
    const got = c.issuez_range_diff_commits(h, b, &before, b, &more, null, &d, &err);
    try expect.code(c.ISSUEZ_OK, got, err);
    defer c.issuez_range_diff_free(d);
    try testing.expectEqual(3, c.issuez_range_diff_len(d));
    const same = c.issuez_range_diff_at(d, 0).*;
    try testing.expectEqual(@as(c_uint, c.ISSUEZ_COMMIT_SAME), same.change);
    try expect.str("Shout", same.subject);
    try testing.expectEqual(0, same.line_count);
    const first = c.issuez_range_diff_at(d, 1);
    try testing.expectEqual(@as(c_uint, c.ISSUEZ_COMMIT_CHANGED), first.*.change);
    try testing.expect(fixture.oidEql(first.*.old_commit, before));
    try testing.expect(fixture.oidEql(first.*.new_commit, amended));
    try expect.str("Count on", first.*.subject);
    try testing.expect(first.*.line_count > 0);
    try testing.expect(c.issuez_range_pair_line_at(first, 0).len > 0);
    try testing.expect(c.issuez_range_pair_line_at(first, first.*.line_count).ptr == null);
    const second = c.issuez_range_diff_at(d, 2).*;
    try testing.expectEqual(@as(c_uint, c.ISSUEZ_COMMIT_ADDED), second.change);
    try testing.expectEqual(0, second.old_commit.len);
    const none = c.issuez_range_diff_commits(h, b, null, b, &more, null, &d, &err);
    try expect.code(c.ISSUEZ_E_INVALID_ARGUMENT, none, err);
}

const Merging = struct {
    x: *Code,
    h: *c.issuez_repo,

    fn run(m: Merging, id: c.issuez_str, ops: []const c.issuez_op) !*c.issuez_merge {
        var out: ?*c.issuez_merge = null;
        var err: ?*c.issuez_error = null;
        defer c.issuez_error_free(err);
        const got = c.issuez_patch_merge(
            m.h,
            id,
            ops.ptr,
            ops.len,
            &fixture.ada,
            null,
            &out,
            &err,
        );
        try expect.code(c.ISSUEZ_OK, got, err);
        return out.?;
    }

    fn refuses(
        m: Merging,
        id: c.issuez_str,
        want: c.issuez_code,
        ops: []const c.issuez_op,
    ) !void {
        var out: ?*c.issuez_merge = null;
        var err: ?*c.issuez_error = null;
        defer c.issuez_error_free(err);
        const ada = &fixture.ada;
        const got = c.issuez_patch_merge(m.h, id, ops.ptr, ops.len, ada, null, &out, &err);
        try expect.code(want, got, err);
        try testing.expect(out == null);
    }

    fn preview(m: Merging, id: c.issuez_str, ops: []const c.issuez_op) !*c.issuez_merge {
        var out: ?*c.issuez_merge = null;
        var err: ?*c.issuez_error = null;
        defer c.issuez_error_free(err);
        const got = c.issuez_patch_merge_preview(m.h, id, ops.ptr, ops.len, null, &out, &err);
        try expect.code(c.ISSUEZ_OK, got, err);
        return out.?;
    }
};

fn outcomeOf(m: *const c.issuez_merge) c_uint {
    return c.issuez_merge_info_of(m).*.outcome;
}

// covers: issuez_merge_info_of, issuez_merge_free, issuez_patch_merge_preview
// covers: issuez_merge_closing_count, issuez_merge_closing_at, issuez_opt_merge_message
// covers: issuez_opt_dry_run, issuez_opt_delete_head, issuez_opt_merge_strategy
test "issuez_patch_merge: into the base branch of a repository that has no work tree" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const bug = try fixture.titled(x.r.handle, "Too quiet");
    const made = try x.propose();
    const id = made.idStr();
    _ = try fixture.update(x.r.handle, id, &.{c.issuez_add_closes(bug.idStr())});
    // The base moves on.
    _ = try x.r.git(&.{ "checkout", "-q", "main" });
    _ = try x.r.git(&.{ "commit", "-q", "--allow-empty", "-m", "Meanwhile" });
    const moved = try x.at("main");
    _ = try x.r.git(&.{ "checkout", "-q", "--detach" });
    const on: Merging = .{ .x = &x, .h = x.r.handle };

    {
        const m = try on.preview(id, &.{});
        defer c.issuez_merge_free(m);
        const info = c.issuez_merge_info_of(m).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_READY), info.outcome);
        try testing.expect(info.conflicts_known and !info.found and info.commit.len == 0);
        try testing.expect(fixture.oidEql(info.revision, x.fix));
        try expect.str("main", info.base);
    }
    {
        const m = try on.run(id, &.{c.issuez_opt_dry_run(true)});
        defer c.issuez_merge_free(m);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_READY), outcomeOf(m));
        const closing = c.issuez_merge_closing_at(m, 0).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_CLOSING_CLOSED), closing.result);
        try testing.expect(fixture.oidEql(try x.at("main"), moved));
    }
    const ff = c.issuez_opt_merge_strategy(c.ISSUEZ_MERGE_STRATEGY_FF_ONLY);
    try on.refuses(id, c.ISSUEZ_E_GUARD, &.{ff});
    {
        const m = try on.run(id, &.{
            c.issuez_opt_merge_strategy(c.ISSUEZ_MERGE_STRATEGY_SQUASH),
            c.issuez_opt_merge_message(str("Shout, at last")),
            c.issuez_opt_delete_head(true),
            c.issuez_set_revision(x.fix),
        });
        defer c.issuez_merge_free(m);
        const info = c.issuez_merge_info_of(m).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_MERGED), info.outcome);
        try testing.expect(fixture.oidEql(info.commit, try x.at("main")));
        try testing.expect(fixture.oidEql(moved, try x.at("main~1")));
        try testing.expectEqual(0, info.trouble);
        // Nowhere else to follow.
        try testing.expectEqual(0, info.local_base);
        try expect.str("fix", info.head);
        try testing.expectEqual(0, info.head_remote);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_BRANCH_DELETE_DELETED), info.head_local);
        try testing.expectEqual(1, c.issuez_merge_closing_count(m));
        const closing = c.issuez_merge_closing_at(m, 0).*;
        try expect.str(bug.idSlice(), closing.id);
        try expect.str("Too quiet", closing.title);
        try testing.expect(closing.message.ptr == null);
        try testing.expectEqual(0, c.issuez_merge_conflict_count(m));
        try testing.expectEqual(0, c.issuez_merge_obstacle_count(m));
    }
    const said = try x.r.git(&.{ "log", "-1", "--format=%an: %s", "main" });
    try testing.expect(std.mem.endsWith(u8, std.mem.trim(u8, said, "\n"), ": Shout, at last"));
    const i = try fixture.load(x.r.handle, id);
    defer c.issuez_issue_free(i);
    const p = c.issuez_issue_patch(i).*;
    try testing.expectEqual(@as(c_uint, c.ISSUEZ_PATCH_MERGED), p.status);
    try testing.expect(fixture.oidEql(p.merged_revision, x.fix));
    try on.refuses(bug.idStr(), c.ISSUEZ_E_INVALID_VALUE, &.{});
}

// covers: issuez_merge_obstacle_count, issuez_merge_obstacle_at, issuez_merge_conflict_count
// covers: issuez_merge_conflict_at, issuez_opt_required_approvals, issuez_opt_force
test "issuez_patch_merge: what is in its way" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    const h = x.r.handle;
    const on: Merging = .{ .x = &x, .h = h };
    const made = try x.propose();
    const id = made.idStr();
    const bug = try fixture.titled(h, "First this");
    _ = try fixture.update(h, id, &.{c.issuez_add_blocker(bug.idStr())});
    const said = try x.review(id, c.ISSUEZ_VERDICT_REQUEST_CHANGES, &.{}, &.{
        c.issuez_set_comment(str("No")),
    });
    const two = c.issuez_opt_required_approvals(2);
    const force = c.issuez_opt_force(true);
    const preview_and_merge = [_]*c.issuez_merge{
        try on.preview(id, &.{two}),
        try on.run(id, &.{two}),
    };
    for (preview_and_merge) |m| {
        defer c.issuez_merge_free(m);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_REFUSED), outcomeOf(m));
        try expect.str("main", c.issuez_merge_info_of(m).*.base);
        var seen: [3]bool = @splat(false);
        const n = c.issuez_merge_obstacle_count(m);
        try testing.expectEqual(3, n);
        for (0..n) |k| {
            const o = c.issuez_merge_obstacle_at(m, k).*;
            try testing.expect(o.can_force and o.message.len > 0);
            switch (o.kind) {
                c.ISSUEZ_OBSTACLE_APPROVALS => {
                    try testing.expect(o.have == 0 and o.need == 2);
                    try expect.str("it has 0 of 2 approvals", o.message);
                    seen[0] = true;
                },
                c.ISSUEZ_OBSTACLE_CHANGES_REQUESTED => {
                    try expect.str("bob@example.invalid", o.person.*.email);
                    try testing.expect(fixture.oidEql(o.review, said));
                    seen[1] = true;
                },
                c.ISSUEZ_OBSTACLE_BLOCKED_BY => {
                    try expect.str(bug.idSlice(), o.blocker);
                    seen[2] = true;
                },
                else => return error.UnexpectedObstacle,
            }
        }
        try testing.expect(seen[0] and seen[1] and seen[2]);
        try testing.expect(c.issuez_merge_obstacle_at(m, n) == null);
    }
    {
        const m = try on.preview(id, &.{ two, force });
        defer c.issuez_merge_free(m);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_READY), outcomeOf(m));
    }
    // The same lines changed on both sides.
    _ = try x.r.git(&.{ "checkout", "-q", "main" });
    _ = try x.commit("Whisper", "one\n(two)\nthree\n");
    for ([_]*c.issuez_merge{ try on.preview(id, &.{force}), try on.run(id, &.{force}) }) |m| {
        defer c.issuez_merge_free(m);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_CONFLICTS), outcomeOf(m));
        try testing.expect(c.issuez_merge_info_of(m).*.conflicts_known);
        try testing.expectEqual(1, c.issuez_merge_conflict_count(m));
        try expect.str("a.txt", c.issuez_merge_conflict_at(m, 0));
        try testing.expect(c.issuez_merge_conflict_at(m, 1).ptr == null);
    }
    // Another revision than the one looked at.
    _ = try x.r.git(&.{ "checkout", "-q", "fix" });
    const more = try x.commit("Louder", "one\nTWO!\nthree\n");
    _ = try fixture.update(h, id, &.{c.issuez_set_revision(more)});
    {
        const m = try on.run(id, &.{ force, c.issuez_set_revision(x.fix) });
        defer c.issuez_merge_free(m);
        const info = c.issuez_merge_info_of(m).*;
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_SUPERSEDED), info.outcome);
        try testing.expect(fixture.oidEql(info.revision, more));
    }
    const invalid: c.issuez_code = c.ISSUEZ_E_INVALID_VALUE;
    try on.refuses(id, invalid, &.{c.issuez_opt_merge_strategy(5)});
    try on.refuses(id, invalid, &.{c.issuez_opt_required_approvals(-1)});
    try on.refuses(id, invalid, &.{c.issuez_set_title(str("x"))});
}

test "issuez_patch_merge: on a remote, which a clone follows, by the rules of .gitissuez" {
    var x: Code = try .init(.{});
    defer x.r.deinit();
    _ = try x.r.git(&.{ "checkout", "-q", "main" });
    const rules = try std.fs.path.join(x.r.arena(), &.{ x.r.path, ".gitissuez" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = rules,
        .data = "[patches]\n\trequiredApprovals = 1\n",
    });
    _ = try x.r.git(&.{ "add", ".gitissuez" });
    _ = try x.r.git(&.{ "commit", "-q", "-m", "Rules" });
    const hub = try fixture.hub(&x.r, "hub.git");
    _ = try x.r.git(&.{ "push", "-q", "origin", "main", "fix" });
    const h = try x.r.open(&.{c.issuez_opt_patch_remote(str("origin"))});
    defer c.issuez_repo_close(h);
    const made = try x.propose();
    const id = made.idStr();
    const on: Merging = .{ .x = &x, .h = h };
    {
        const m = try on.run(id, &.{});
        defer c.issuez_merge_free(m);
        try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_REFUSED), outcomeOf(m));
        try testing.expectEqual(1, c.issuez_merge_obstacle_at(m, 0).*.need);
    }
    _ = try x.review(id, c.ISSUEZ_VERDICT_APPROVE, &.{}, &.{});
    const m = try on.run(id, &.{c.issuez_opt_delete_head(true)});
    defer c.issuez_merge_free(m);
    const info = c.issuez_merge_info_of(m).*;
    try testing.expectEqual(@as(c_uint, c.ISSUEZ_MERGE_MERGED), info.outcome);
    try expect.str("", info.trouble_message);
    try testing.expectEqual(@as(c_uint, c.ISSUEZ_BRANCH_MOVE_MOVED), info.local_base);
    try testing.expectEqual(@as(c_uint, c.ISSUEZ_BRANCH_DELETE_DELETED), info.head_remote);
    const there = (try fixture.revParse(x.r.arena(), hub, "refs/heads/main")).?;
    try testing.expect(fixture.oidEql(try fixture.oidParse(there), info.commit));
    try testing.expect(try fixture.revParse(x.r.arena(), hub, "refs/heads/fix") == null);
    const ref = try std.fmt.allocPrint(x.r.arena(), "refs/issues/{s}", .{made.idSlice()});
    try testing.expect(try fixture.revParse(x.r.arena(), hub, ref) != null);
}
