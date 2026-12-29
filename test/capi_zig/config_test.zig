//! `.gitissuez`: read and edited.

const std = @import("std");
const testing = std.testing;
const fixture = @import("fixture.zig");
const expect = @import("expect.zig");
const c = fixture.c;

const sample = "# the team's\n[issue]\n\tworkflowStates = todo,doing\n" ++
    "[mirrors]\n\tmaxWrites = 50\n" ++
    "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
    "[person \"ada\"]\n\tname = Ada\n\tgithub = ada-l\n\tgithub = ada-old\n" ++
    "[view \"Bugs\"]\n\tview = board\n\tfilter = label:bug\n\tkey = 5\n" ++
    "[nope]\n\tx = 1\n";

fn load(h: *c.issuez_repo) !*c.issuez_repo_config {
    var cfg: ?*c.issuez_repo_config = null;
    var err: ?*c.issuez_error = null;
    try expect.code(c.ISSUEZ_OK, c.issuez_repo_config_load(h, null, &cfg, &err), err);
    return cfg.?;
}

fn ok(rc: c.issuez_code, err: ?*c.issuez_error) !void {
    try expect.code(c.ISSUEZ_OK, rc, err);
}

fn fails(want: c.issuez_code, rc: c.issuez_code, err: ?*c.issuez_error) !void {
    defer c.issuez_error_free(err);
    try testing.expectEqual(want, rc);
}

fn file(r: *fixture.Repo) ![]const u8 {
    const a = r.arena_state.allocator();
    const path = try std.fs.path.join(a, &.{ r.path, ".gitissuez" });
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(1 << 20));
}

// covers: issuez_repo_config_free, issuez_repo_config_mirror_count, issuez_repo_config_mirror_at
// covers: issuez_repo_config_settings, issuez_repo_config_issue_setting
// covers: issuez_repo_config_person_count, issuez_repo_config_person_at
// covers: issuez_repo_config_login_at
// covers: issuez_repo_config_view_count, issuez_repo_config_view_at
// covers: issuez_repo_config_problem_count, issuez_repo_config_problem_at
test "issuez_repo_config_load: every section, and what was skipped" {
    var r = try fixture.Repo.init(.{ .gitissuez = sample });
    defer r.deinit();
    const cfg = try load(r.handle);
    defer c.issuez_repo_config_free(cfg);
    try testing.expectEqual(@as(usize, 1), c.issuez_repo_config_mirror_count(cfg));
    const m = c.issuez_repo_config_mirror_at(cfg, 0).*;
    try expect.str("github", m.name);
    try expect.str("github:acme/app", m.url);
    try expect.str("gh", m.alias);
    try testing.expect(m.is_default);
    try testing.expect(c.issuez_repo_config_mirror_at(cfg, 1) == null);
    const s = c.issuez_repo_config_settings(cfg).*;
    try testing.expectEqual(@as(u32, 50), s.max_writes);
    try testing.expectEqual(@as(u32, 10), s.max_deletes);
    try expect.str("mirror", s.deletions);
    try expect.str("priority:", s.priority_label);
    try expect.str("status:", s.workflow_label);
    try expect.str("", s.default_mirror);
    try expect.str("", s.commit_numbers);
    try expect.str("todo,doing", c.issuez_repo_config_issue_setting(
        cfg,
        c.ISSUEZ_ISSUE_SETTING_WORKFLOW_STATES,
    ));
    try expect.str("", c.issuez_repo_config_issue_setting(cfg, c.ISSUEZ_ISSUE_SETTING_WORK_DAYS));
    try expect.str("", c.issuez_repo_config_issue_setting(cfg, 99));
    try testing.expectEqual(@as(usize, 1), c.issuez_repo_config_person_count(cfg));
    const p = c.issuez_repo_config_person_at(cfg, 0).*;
    try expect.str("ada", p.key);
    try expect.str("Ada", p.name);
    try expect.str("", p.email);
    try testing.expectEqual(@as(usize, 2), p.login_count);
    try expect.str("ada-old", c.issuez_repo_config_login_at(cfg, 0, 1).*.login);
    try expect.str("github", c.issuez_repo_config_login_at(cfg, 0, 0).*.mirror);
    try testing.expect(c.issuez_repo_config_login_at(cfg, 0, 2) == null);
    try testing.expect(c.issuez_repo_config_login_at(cfg, 1, 0) == null);
    try testing.expect(c.issuez_repo_config_person_at(cfg, 1) == null);
    try testing.expectEqual(@as(usize, 1), c.issuez_repo_config_view_count(cfg));
    const v = c.issuez_repo_config_view_at(cfg, 0).*;
    try expect.str("Bugs", v.name);
    try testing.expectEqual(@as(u32, c.ISSUEZ_VIEW_BOARD), v.kind);
    try testing.expectEqual(@as(u32, c.ISSUEZ_VIEW_SCOPE_OPEN), v.scope);
    try testing.expectEqual(@as(u32, c.ISSUEZ_SORT_RANK), v.sort);
    try testing.expectEqual(@as(u32, 0), v.milestone_scope);
    try testing.expectEqual(@as(u32, 0), v.then);
    try expect.str("label:bug", v.filter);
    try testing.expectEqual(@as(u8, '5'), v.key);
    try testing.expect(c.issuez_repo_config_view_at(cfg, 1) == null);
    try testing.expectEqual(@as(usize, 1), c.issuez_repo_config_problem_count(cfg));
    try testing.expect(c.issuez_repo_config_problem_at(cfg, 0).*.line > 0);
    try testing.expect(c.issuez_repo_config_problem_at(cfg, 1) == null);
    // NULL handles read as empty.
    try testing.expectEqual(@as(usize, 0), c.issuez_repo_config_mirror_count(null));
    try testing.expect(c.issuez_repo_config_settings(null) == null);
    c.issuez_repo_config_free(null);
}

// covers: issuez_repo_config_add_mirror, issuez_repo_config_remove_mirror
// covers: issuez_repo_config_set_mirror_alias, issuez_repo_config_set_mirror_url
test "issuez_repo_config_add_mirror: checked, comments kept, the first stays the default" {
    var r = try fixture.Repo.init(.{ .gitissuez = sample });
    defer r.deinit();
    const h = r.handle;
    var err: ?*c.issuez_error = null;
    var cfg: ?*c.issuez_repo_config = null;
    try ok(c.issuez_repo_config_add_mirror(
        h,
        .{},
        fixture.str("https://codeberg.org/acme/app"),
        fixture.str("cb"),
        false,
        &cfg,
        &err,
    ), err);
    try testing.expect(std.mem.startsWith(u8, try file(&r), "# the team's\n"));
    try testing.expectEqual(@as(usize, 2), c.issuez_repo_config_mirror_count(cfg));
    const added = c.issuez_repo_config_mirror_at(cfg, 1).*;
    try expect.str("codeberg", added.name);
    try expect.str("forgejo:acme/app", added.url);
    try expect.str("github", c.issuez_repo_config_settings(cfg).*.default_mirror);
    c.issuez_repo_config_free(cfg);
    // The same repository again, a taken alias, a bad URL: refused.
    try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_add_mirror(
        h,
        .{},
        fixture.str("github:acme/app"),
        .{},
        false,
        null,
        &err,
    ), err);
    err = null;
    try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_add_mirror(
        h,
        fixture.str("gitea"),
        fixture.str("gitea:acme/app"),
        fixture.str("gh"),
        false,
        null,
        &err,
    ), err);
    err = null;
    try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_add_mirror(
        h,
        .{},
        fixture.str("not a url"),
        .{},
        false,
        null,
        &err,
    ), err);
    err = null;
    // Alias and URL.
    try ok(
        c.issuez_repo_config_set_mirror_alias(
            h,
            fixture.str("codeberg"),
            fixture.str("berg"),
            null,
            &err,
        ),
        err,
    );
    try ok(c.issuez_repo_config_set_mirror_url(
        h,
        fixture.str("codeberg"),
        fixture.str("forgejo:acme/other"),
        &cfg,
        &err,
    ), err);
    const moved = c.issuez_repo_config_mirror_at(cfg, 1).*;
    try expect.str("berg", moved.alias);
    try expect.str("forgejo:acme/other", moved.url);
    c.issuez_repo_config_free(cfg);
    try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_set_mirror_alias(
        h,
        fixture.str("codeberg"),
        fixture.str("github"),
        null,
        &err,
    ), err);
    err = null;
    try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_set_mirror_url(
        h,
        fixture.str("codeberg"),
        fixture.str("github:acme/app"),
        null,
        &err,
    ), err);
    err = null;
    try fails(c.ISSUEZ_E_NOT_FOUND, c.issuez_repo_config_set_mirror_url(
        h,
        fixture.str("nope"),
        fixture.str("github:a/b"),
        null,
        &err,
    ), err);
    err = null;
    // Removed: its default goes with it, as one mirror needs none.
    try ok(c.issuez_repo_config_remove_mirror(h, fixture.str("codeberg"), &cfg, &err), err);
    try testing.expectEqual(@as(usize, 1), c.issuez_repo_config_mirror_count(cfg));
    try expect.str("", c.issuez_repo_config_settings(cfg).*.default_mirror);
    c.issuez_repo_config_free(cfg);
    try fails(
        c.ISSUEZ_E_NOT_FOUND,
        c.issuez_repo_config_remove_mirror(h, fixture.str("codeberg"), null, &err),
        err,
    );
}

// covers: issuez_repo_config_set_setting, issuez_repo_config_set_issue_setting
test "issuez_repo_config_set_setting: checked; the default unsets" {
    var r = try fixture.Repo.init(.{ .gitissuez = sample });
    defer r.deinit();
    const h = r.handle;
    var err: ?*c.issuez_error = null;
    var cfg: ?*c.issuez_repo_config = null;
    try ok(
        c.issuez_repo_config_set_setting(
            h,
            c.ISSUEZ_CONFIG_DELETIONS,
            fixture.str("hub"),
            null,
            &err,
        ),
        err,
    );
    try ok(
        c.issuez_repo_config_set_setting(
            h,
            c.ISSUEZ_CONFIG_MAX_WRITES,
            fixture.str("500"),
            &cfg,
            &err,
        ),
        err,
    );
    try expect.str("hub", c.issuez_repo_config_settings(cfg).*.deletions);
    try testing.expectEqual(@as(u32, 500), c.issuez_repo_config_settings(cfg).*.max_writes);
    c.issuez_repo_config_free(cfg);
    try testing.expect(std.mem.indexOf(u8, try file(&r), "maxWrites") == null);
    try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_set_setting(
        h,
        c.ISSUEZ_CONFIG_DEFAULT_MIRROR,
        fixture.str("nope"),
        null,
        &err,
    ), err);
    err = null;
    try fails(
        c.ISSUEZ_E_INVALID_ARGUMENT,
        c.issuez_repo_config_set_setting(h, 99, .{}, null, &err),
        err,
    );
    err = null;
    try ok(c.issuez_repo_config_set_issue_setting(
        h,
        c.ISSUEZ_ISSUE_SETTING_HOURS_PER_DAY,
        fixture.str("6"),
        &cfg,
        &err,
    ), err);
    try expect.str(
        "6",
        c.issuez_repo_config_issue_setting(cfg, c.ISSUEZ_ISSUE_SETTING_HOURS_PER_DAY),
    );
    c.issuez_repo_config_free(cfg);
    try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_set_issue_setting(
        h,
        c.ISSUEZ_ISSUE_SETTING_HOURS_PER_DAY,
        fixture.str("25"),
        null,
        &err,
    ), err);
    err = null;
    try fails(
        c.ISSUEZ_E_INVALID_ARGUMENT,
        c.issuez_repo_config_set_issue_setting(h, 0, .{}, null, &err),
        err,
    );
}

// covers: issuez_repo_config_add_person, issuez_repo_config_set_person_field
// covers: issuez_repo_config_set_person_logins, issuez_repo_config_remove_person
test "issuez_repo_config_add_person: keyed from the name, fields and logins, removed" {
    var r = try fixture.Repo.init(.{ .gitissuez = sample });
    defer r.deinit();
    const h = r.handle;
    var err: ?*c.issuez_error = null;
    var cfg: ?*c.issuez_repo_config = null;
    // "Ada" again: a key of its own.
    try ok(c.issuez_repo_config_add_person(h, fixture.str("Ada Byron"), &cfg, &err), err);
    try testing.expectEqual(@as(usize, 2), c.issuez_repo_config_person_count(cfg));
    const key = c.issuez_repo_config_person_at(cfg, 1).*.key;
    try expect.str("ada-2", key);
    c.issuez_repo_config_free(cfg);
    const k = fixture.str("ada-2");
    try ok(
        c.issuez_repo_config_set_person_field(
            h,
            k,
            c.ISSUEZ_PERSON_EMAIL,
            fixture.str("ada@example.invalid"),
            null,
            &err,
        ),
        err,
    );
    try ok(
        c.issuez_repo_config_set_person_logins(
            h,
            k,
            fixture.str("github"),
            fixture.str("ada2, ada3"),
            &cfg,
            &err,
        ),
        err,
    );
    const p = c.issuez_repo_config_person_at(cfg, 1).*;
    try expect.str("ada@example.invalid", p.email);
    try testing.expectEqual(@as(usize, 2), p.login_count);
    c.issuez_repo_config_free(cfg);
    try fails(c.ISSUEZ_E_NOT_FOUND, c.issuez_repo_config_set_person_logins(
        h,
        k,
        fixture.str("nope"),
        fixture.str("x"),
        null,
        &err,
    ), err);
    err = null;
    try fails(
        c.ISSUEZ_E_INVALID_ARGUMENT,
        c.issuez_repo_config_set_person_field(h, k, 7, .{}, null, &err),
        err,
    );
    err = null;
    try fails(
        c.ISSUEZ_E_INVALID_VALUE,
        c.issuez_repo_config_add_person(h, fixture.str(" "), null, &err),
        err,
    );
    err = null;
    try ok(c.issuez_repo_config_remove_person(h, k, &cfg, &err), err);
    try testing.expectEqual(@as(usize, 1), c.issuez_repo_config_person_count(cfg));
    c.issuez_repo_config_free(cfg);
    try fails(c.ISSUEZ_E_NOT_FOUND, c.issuez_repo_config_remove_person(h, k, null, &err), err);
}

// covers: issuez_repo_config_set_view, issuez_repo_config_remove_view
test "issuez_repo_config_set_view: only what differs from the view's defaults" {
    var r = try fixture.Repo.init(.{});
    defer r.deinit();
    const h = r.handle;
    var err: ?*c.issuez_error = null;
    var cfg: ?*c.issuez_repo_config = null;
    var v: c.issuez_config_view = std.mem.zeroes(c.issuez_config_view);
    v.name = fixture.str("Late");
    v.kind = c.ISSUEZ_VIEW_TIMELINE;
    v.filter = fixture.str("is:blocked");
    v.tree = true;
    try ok(c.issuez_repo_config_set_view(h, &v, &cfg, &err), err);
    const got = c.issuez_repo_config_view_at(cfg, 0).*;
    try expect.str("is:blocked", got.filter);
    try testing.expectEqual(@as(u32, c.ISSUEZ_SORT_START_DATE), got.sort);
    try testing.expect(got.tree);
    c.issuez_repo_config_free(cfg);
    const text = try file(&r);
    try testing.expect(std.mem.indexOf(u8, text, "tree") == null);
    try testing.expect(std.mem.indexOf(u8, text, "sort") == null);
    // Outside the enums, or a milestones value on another view: refused,
    // and nothing written.
    const bad = [_]struct { []const u8, u32 }{
        .{ "kind", 0 },
        .{ "kind", 9 },
        .{ "scope", 9 },
        .{ "sort", c.ISSUEZ_SORT_NUMBER },
        .{ "sort", 99 },
        .{ "then", c.ISSUEZ_SORT_COMMENTS },
        .{ "milestone_scope", c.ISSUEZ_MILESTONE_SCOPE_RETIRED },
        .{ "milestone_sort", c.ISSUEZ_MILESTONE_SORT_NAME },
        // The view's tree is set.
        .{ "kind", c.ISSUEZ_VIEW_MILESTONES },
    };
    inline for (bad) |b| {
        var x = v;
        @field(x, b[0]) = b[1];
        try fails(c.ISSUEZ_E_INVALID_VALUE, c.issuez_repo_config_set_view(h, &x, null, &err), err);
        err = null;
    }
    try testing.expectEqualStrings(text, try file(&r));
    // A milestones view, its own scope and sort.
    var ms: c.issuez_config_view = std.mem.zeroes(c.issuez_config_view);
    ms.name = fixture.str("Health");
    ms.kind = c.ISSUEZ_VIEW_MILESTONES;
    ms.milestone_scope = c.ISSUEZ_MILESTONE_SCOPE_ALL;
    ms.milestone_sort = c.ISSUEZ_MILESTONE_SORT_HEALTH;
    try ok(c.issuez_repo_config_set_view(h, &ms, &cfg, &err), err);
    const back = c.issuez_repo_config_view_at(cfg, 1).*;
    try testing.expectEqual(ms.milestone_scope, back.milestone_scope);
    try testing.expectEqual(ms.milestone_sort, back.milestone_sort);
    try testing.expectEqual(@as(u32, 0), back.sort);
    c.issuez_repo_config_free(cfg);
    try ok(c.issuez_repo_config_remove_view(h, fixture.str("Health"), null, &err), err);
    try fails(c.ISSUEZ_E_INVALID_ARGUMENT, c.issuez_repo_config_set_view(h, null, null, &err), err);
    err = null;
    try ok(c.issuez_repo_config_remove_view(h, fixture.str("Late"), &cfg, &err), err);
    try testing.expectEqual(@as(usize, 0), c.issuez_repo_config_view_count(cfg));
    c.issuez_repo_config_free(cfg);
    try fails(
        c.ISSUEZ_E_NOT_FOUND,
        c.issuez_repo_config_remove_view(h, fixture.str("Late"), null, &err),
        err,
    );
}

test "issuez_repo_config_load: none, and a bare clone can't be written" {
    var r = try fixture.Repo.init(.{ .bare = true });
    defer r.deinit();
    const cfg = try load(r.handle);
    try testing.expectEqual(@as(usize, 0), c.issuez_repo_config_mirror_count(cfg));
    c.issuez_repo_config_free(cfg);
    var err: ?*c.issuez_error = null;
    try fails(
        c.ISSUEZ_E_UNSUPPORTED,
        c.issuez_repo_config_add_person(r.handle, fixture.str("Ada"), null, &err),
        err,
    );
}
