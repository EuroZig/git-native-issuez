//! Completing a filter, and fuzzy matching.

const std = @import("std");
const testing = std.testing;
const fixture = @import("fixture.zig");
const expect = @import("expect.zig");
const c = fixture.c;

fn complete(
    h: *c.issuez_repo,
    milestones: bool,
    text: []const u8,
    cursor: usize,
) !*c.issuez_completion {
    var out: ?*c.issuez_completion = null;
    var err: ?*c.issuez_error = null;
    const t = fixture.str(text);
    const rc = if (milestones)
        c.issuez_complete_milestone_filter(h, t, cursor, 0, null, &out, &err)
    else
        c.issuez_complete_filter(h, t, cursor, 0, null, &out, &err);
    try expect.code(c.ISSUEZ_OK, rc, err);
    return out.?;
}

// covers: issuez_completion_start, issuez_completion_end, issuez_completion_len
// covers: issuez_completion_at, issuez_completion_position_at, issuez_completion_free
test "issuez_complete_filter: the cursor's term, values by how many issues have them" {
    var r = try fixture.Repo.init(.{});
    defer r.deinit();
    const h = r.handle;
    const v1 = try fixture.milestone(h, "v1.0");
    _ = try fixture.create(h, &.{
        c.issuez_set_title(fixture.str("Login")),
        c.issuez_add_label(fixture.str("bug")),
        c.issuez_add_label(fixture.str("ui")),
    });
    _ = try fixture.create(h, &.{
        c.issuez_set_title(fixture.str("Crash")),
        c.issuez_add_label(fixture.str("bug")),
        c.issuez_set_milestone(v1.idStr()),
    });

    const got = try complete(h, false, "x -l:bu y", 6);
    defer c.issuez_completion_free(got);
    try testing.expectEqual(@as(usize, 2), c.issuez_completion_start(got));
    try testing.expectEqual(@as(usize, 7), c.issuez_completion_end(got));
    try testing.expectEqual(@as(usize, 1), c.issuez_completion_len(got));
    const it = c.issuez_completion_at(got, 0).*;
    try expect.str("-label:bug", it.text);
    try expect.str("bug", it.display);
    try expect.str("2 issues", it.detail);
    try testing.expectEqual(@as(u32, c.ISSUEZ_COMPLETION_LABEL), it.kind);
    try testing.expect(it.score > 0);
    try testing.expectEqual(@as(usize, 2), it.position_count);
    try testing.expectEqual(@as(u32, 0), c.issuez_completion_position_at(got, 0, 0));
    try testing.expectEqual(@as(u32, 1), c.issuez_completion_position_at(got, 0, 1));
    const none = std.math.maxInt(u32);
    try testing.expectEqual(none, c.issuez_completion_position_at(got, 0, 2));
    try testing.expectEqual(none, c.issuez_completion_position_at(got, 1, 0));
    try testing.expect(c.issuez_completion_at(got, 1) == null);

    // A key's values; the keys, a value to follow.
    const ms = try complete(h, false, "m:", 2);
    defer c.issuez_completion_free(ms);
    const m = c.issuez_completion_at(ms, 0).*;
    try expect.str("milestone:v1.0", m.text);
    try expect.str("open, 1 issue", m.detail);
    try testing.expectEqual(@as(u32, c.ISSUEZ_COMPLETION_MILESTONE), m.kind);
    const keys = try complete(h, false, "", 99);
    defer c.issuez_completion_free(keys);
    try testing.expectEqual(@as(usize, 8), c.issuez_completion_len(keys));
    const key = c.issuez_completion_at(keys, 0).*;
    try expect.str("label:", key.text);
    try testing.expectEqual(@as(u32, c.ISSUEZ_COMPLETION_KEY), key.kind);

    var err: ?*c.issuez_error = null;
    try testing.expectEqual(
        @as(c_uint, c.ISSUEZ_E_INVALID_ARGUMENT),
        c.issuez_complete_filter(h, fixture.str(""), 0, 0, null, null, &err),
    );
    c.issuez_error_free(err);
    // NULL handles read as nothing.
    try testing.expectEqual(@as(usize, 0), c.issuez_completion_len(null));
    c.issuez_completion_free(null);
}

test "issuez_complete_milestone_filter: keys, values, names" {
    var r = try fixture.Repo.init(.{});
    defer r.deinit();
    const h = r.handle;
    _ = try fixture.milestone(h, "2026 Q4");
    const is = try complete(h, true, "is:ov", 5);
    defer c.issuez_completion_free(is);
    try expect.str("is:overdue", c.issuez_completion_at(is, 0).*.text);
    try testing.expectEqual(@as(u32, c.ISSUEZ_COMPLETION_IS), c.issuez_completion_at(is, 0).*.kind);
    // A name with a blank, by its longest piece.
    const name = try complete(h, true, "q4", 2);
    defer c.issuez_completion_free(name);
    const it = c.issuez_completion_at(name, 0).*;
    try expect.str("\"2026 Q4\"", it.text);
    try expect.str("2026 Q4", it.display);
    try expect.str("open", it.detail);
}

test "issuez_fuzzy_match: score and positions, in order or not at all" {
    var score: i32 = 0;
    var positions: [c.ISSUEZ_FUZZY_MAX_QUERY]u32 = undefined;
    var n: usize = 0;
    try testing.expect(c.issuez_fuzzy_match(
        fixture.str("V1"),
        fixture.str("Q4 v1 later"),
        &score,
        &positions,
        &n,
    ));
    try testing.expectEqual(@as(usize, 2), n);
    try testing.expectEqualSlices(u32, &.{ 3, 4 }, positions[0..n]);
    var better: i32 = 0;
    const s = fixture.str;
    try testing.expect(c.issuez_fuzzy_match(s("v1"), s("v1.0"), &better, null, null));
    try testing.expect(better > score);
    try testing.expect(!c.issuez_fuzzy_match(s("ub"), s("bug"), null, null, null));
    try testing.expect(c.issuez_fuzzy_match(s(""), s("bug"), &score, null, &n));
    try testing.expectEqual(@as(i32, 0), score);
    try testing.expectEqual(@as(usize, 0), n);
}
