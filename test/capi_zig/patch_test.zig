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
    try testing.expectEqual(field, c.issuez_problems_at(problems, 0).*.field);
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
