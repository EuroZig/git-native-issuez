//! Fuzzy matching, for completion and pickers: whether a query's
//! characters appear in a candidate in order, and how well.
//!
//! ASCII letters match in any case; other bytes match as they are, a UTF-8
//! sequence as a whole: a position is never inside one. A match scores
//! for each character, more at the candidate's start, at a word's start
//! (after a space, `-`, `_`, `/`, `:` or `.`, or a capital after a small
//! letter) and in runs; gaps, a late start and a longer candidate cost.
//! So `bu` ranks `bug` over `rebuild`, and `v1` ranks `v1.0` over
//! `Q4 v1 later`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const stableSort = @import("../sort.zig").stable;

/// Bytes of a query that can match; a longer one matches nothing.
pub const max_query = 32;
/// Bytes of a candidate that can be matched; a longer one isn't.
pub const max_candidate = 256;
/// The candidates `rank` looks at; those after aren't.
pub const max_candidates = 1024;

pub const Match = struct {
    score: i32,
    /// Byte offsets into the candidate of the query's characters, in order:
    /// each the first byte of its character.
    positions_buf: [max_query]u16 = undefined,
    len: u8 = 0,

    pub fn positions(m: *const Match) []const u16 {
        return m.positions_buf[0..m.len];
    }
};

const score_match = 16;
const bonus_start = 10;
const bonus_word = 8;
const bonus_camel = 7;
const bonus_run = 12;
const gap_open = 3;
const gap_extend = 1;
/// Per character before the first match, up to this.
const lead_max = 12;
/// Per two characters the candidate has more than the query, up to this.
const length_max = 16;
/// No match ends here: far below any score.
const none: i32 = -1_000_000;

/// Where each character starts: a UTF-8 sequence's bytes are one, an
/// invalid byte is one alone.
fn units(s: []const u8, out: []u16) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        assert(n < out.len);
        out[n] = @intCast(i);
        n += 1;
        i += seqLen(s, i);
    }
    return n;
}

fn seqLen(s: []const u8, i: usize) usize {
    const want: usize = switch (s[i]) {
        0xC0...0xDF => 2,
        0xE0...0xEF => 3,
        0xF0...0xF7 => 4,
        else => 1,
    };
    if (i + want > s.len) return 1;
    for (s[i + 1 .. i + want]) |c| if (c & 0xC0 != 0x80) return 1;
    return want;
}

fn unitAt(s: []const u8, starts: []const u16, n: usize, k: usize) []const u8 {
    const end = if (k + 1 < n) starts[k + 1] else s.len;
    return s[starts[k]..end];
}

fn same(a: []const u8, b: []const u8) bool {
    if (a.len == 1 and b.len == 1) return std.ascii.toLower(a[0]) == std.ascii.toLower(b[0]);
    return std.mem.eql(u8, a, b);
}

fn isSeparator(c: u8) bool {
    return switch (c) {
        ' ', '\t', '-', '_', '/', ':', '.' => true,
        else => false,
    };
}

/// What matching the character starting at byte `at` is worth beyond any.
fn bonus(s: []const u8, at: usize) i32 {
    if (at == 0) return bonus_start;
    const prev = s[at - 1];
    if (isSeparator(prev)) return bonus_word;
    if (std.ascii.isLower(prev) and std.ascii.isUpper(s[at])) return bonus_camel;
    return 0;
}

/// The best match of `query` in `candidate`; null when its characters
/// aren't all there in order, or either is over its limit. An empty query
/// matches everything, with score 0.
pub fn match(query: []const u8, candidate: []const u8) ?Match {
    if (query.len == 0) return .{ .score = 0 };
    if (query.len > max_query or candidate.len > max_candidate) return null;
    var qs: [max_query]u16 = undefined;
    var cs: [max_candidate]u16 = undefined;
    const n = units(query, &qs);
    const m = units(candidate, &cs);
    if (n > m) return null;

    // Cheap first: in order at all?
    var j: usize = 0;
    for (0..n) |i| {
        const q = unitAt(query, &qs, n, i);
        while (j < m and !same(q, unitAt(candidate, &cs, m, j))) j += 1;
        if (j == m) return null;
        j += 1;
    }

    // table[i][j]: the best score with query character i at candidate
    // character j.
    var table: [max_query][max_candidate]i32 = undefined;
    for (0..n) |i| {
        const q = unitAt(query, &qs, n, i);
        // The best from the row above with a gap of one or more before j.
        var run: i32 = none;
        for (0..m) |c| {
            if (i > 0 and c >= 2) run = @max(run - gap_extend, table[i - 1][c - 2] - gap_open);
            if (!same(q, unitAt(candidate, &cs, m, c))) {
                table[i][c] = none;
                continue;
            }
            const here = score_match + bonus(candidate, cs[c]);
            if (i == 0) {
                table[i][c] = here - @as(i32, @intCast(@min(c, lead_max)));
                continue;
            }
            var best = run;
            if (c >= 1) best = @max(best, table[i - 1][c - 1] + bonus_run);
            table[i][c] = if (best > none / 2) best + here else none;
        }
    }

    var end: usize = 0;
    var top: i32 = none;
    for (0..m) |c| if (table[n - 1][c] > top) {
        top = table[n - 1][c];
        end = c;
    };
    assert(top > none / 2);

    var out: Match = .{ .score = top, .len = @intCast(n) };
    const extra: i32 = @intCast(@min((m - n) / 2, length_max));
    out.score -= extra;
    // Back from the end, the way the best score came.
    var c = end;
    var i = n - 1;
    while (true) {
        out.positions_buf[i] = cs[c];
        if (i == 0) break;
        const before = table[i][c] - score_match - bonus(candidate, cs[c]);
        var k = c - 1;
        const found = while (true) {
            const step: i32 = if (k + 1 == c)
                bonus_run
            else
                -gap_open - gap_extend * @as(i32, @intCast(c - k - 2));
            if (table[i - 1][k] > none / 2 and table[i - 1][k] + step == before) break k;
            if (k == 0) unreachable;
            k -= 1;
        };
        c = found;
        i -= 1;
    }
    return out;
}

pub const Candidate = struct {
    text: []const u8,
    /// Orders equal scores, highest first: how many use it, say.
    weight: u32 = 0,
};

pub const Ranked = struct {
    /// Into the candidates.
    index: u32,
    match: Match,
};

/// The candidates `query` matches, best first; equal scores by weight,
/// then by text. At most `limit`, from the first `max_candidates`.
pub fn rank(
    arena: Allocator,
    query: []const u8,
    candidates: []const Candidate,
    limit: usize,
) Allocator.Error![]const Ranked {
    var out: std.ArrayList(Ranked) = .empty;
    const looked = candidates[0..@min(candidates.len, max_candidates)];
    for (looked, 0..) |cand, n| {
        const m = match(query, cand.text) orelse continue;
        try out.append(arena, .{ .index = @intCast(n), .match = m });
    }
    const Ctx = struct {
        candidates: []const Candidate,
        fn lessThan(ctx: @This(), a: Ranked, b: Ranked) bool {
            if (a.match.score != b.match.score) return a.match.score > b.match.score;
            const wa = ctx.candidates[a.index].weight;
            const wb = ctx.candidates[b.index].weight;
            if (wa != wb) return wa > wb;
            const ta = ctx.candidates[a.index].text;
            const tb = ctx.candidates[b.index].text;
            return std.mem.order(u8, ta, tb) == .lt;
        }
    };
    stableSort(Ranked, out.items, Ctx{ .candidates = candidates }, Ctx.lessThan);
    return out.items[0..@min(out.items.len, limit)];
}

const testing = std.testing;

fn scoreOf(q: []const u8, c: []const u8) i32 {
    return (match(q, c) orelse return none).score;
}

test match {
    try testing.expect(match("bu", "bug") != null);
    try testing.expect(match("BU", "rebuild") != null);
    try testing.expect(match("ub", "bug") == null);
    try testing.expect(match("bugs", "bug") == null);
    try testing.expectEqual(@as(i32, 0), match("", "anything").?.score);
    // Better at the start, at a word's start, in a run.
    try testing.expect(scoreOf("bu", "bug") > scoreOf("bu", "rebuild"));
    try testing.expect(scoreOf("v1", "v1.0") > scoreOf("v1", "Q4 v1 later"));
    try testing.expect(scoreOf("v1", "Q4 v1 later") > scoreOf("v1", "very 1"));
    try testing.expect(scoreOf("ms", "milestone") > none);
    try testing.expect(scoreOf("ms", "my-stuff") > scoreOf("ms", "milestone"));
    try testing.expect(scoreOf("bug", "bug") > scoreOf("bug", "bugfix"));
    try testing.expect(scoreOf("ui", "ui-kit") > scoreOf("ui", "build"));
    try testing.expect(scoreOf("ib", "isBlocked") > scoreOf("ib", "ribbon"));
}

test "match: positions, the best path" {
    const p = match("v1", "Q4 v1 later").?;
    try testing.expectEqualSlices(u16, &.{ 3, 4 }, p.positions());
    // Not the first `b`: the word start and the run are worth more.
    const q = match("bl", "sub-block").?;
    try testing.expectEqualSlices(u16, &.{ 4, 5 }, q.positions());
    const r = match("ms", "milestone").?;
    try testing.expectEqualSlices(u16, &.{ 0, 4 }, r.positions());
}

test "match: UTF-8 kept whole, limits" {
    // `ü` is two bytes: matched as one, positions at its first.
    const m = match("üb", "Übung über").?;
    try testing.expectEqualSlices(u16, &.{ 7, 9 }, m.positions());
    // Only ASCII folds.
    try testing.expect(match("ü", "Ü") == null);
    // A lone continuation byte is a character of its own.
    try testing.expect(match("\x80", "a\x80") != null);
    const long_q: [max_query + 1]u8 = @splat('a');
    try testing.expect(match(&long_q, &long_q) == null);
    const long_c: [max_candidate + 1]u8 = @splat('a');
    try testing.expect(match("a", &long_c) == null);
    try testing.expect(match("a", long_c[0..max_candidate]) != null);
}

test rank {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cands = [_]Candidate{
        .{ .text = "rebuild", .weight = 9 },
        .{ .text = "bug", .weight = 1 },
        .{ .text = "docs", .weight = 5 },
        .{ .text = "Bug", .weight = 3 },
        .{ .text = "bugz", .weight = 3 },
    };
    const got = try rank(a, "bu", &cands, 10);
    var names: [4][]const u8 = undefined;
    for (got, 0..) |r, n| names[n] = cands[r.index].text;
    try testing.expectEqual(@as(usize, 4), got.len);
    // Equal scores by weight: Bug before bug; then the longer, the rest.
    try testing.expectEqualStrings("Bug", names[0]);
    try testing.expectEqualStrings("bug", names[1]);
    try testing.expectEqualStrings("bugz", names[2]);
    try testing.expectEqualStrings("rebuild", names[3]);
    try testing.expectEqual(@as(usize, 2), (try rank(a, "bu", &cands, 2)).len);
    // Empty: all, by weight, ties by text.
    const all = try rank(a, "", &cands, 10);
    try testing.expectEqualStrings("rebuild", cands[all[0].index].text);
    try testing.expectEqualStrings("Bug", cands[all[2].index].text);
    try testing.expectEqualStrings("bugz", cands[all[3].index].text);
}
