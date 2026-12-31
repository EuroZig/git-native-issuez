//! Grammars of the trailers patches use (format.md §12): what a patch, a
//! line comment and a review verdict carry. As in `fields.zig`, a value
//! that doesn't parse is kept and reported, never used.

const std = @import("std");
const Allocator = std.mem.Allocator;
const attachment_fmt = @import("attachment.zig");

pub const Sha256 = attachment_fmt.Sha256;

/// `X-Kind`: what an issue ref holds.
pub const Kind = enum {
    issue,
    /// A proposed change: revisions, reviews, merging.
    patch,
    /// A kind this version doesn't know. No forge takes it as an issue.
    other,

    /// No `X-Kind`, or an empty one, is an issue.
    pub fn parse(value: ?[]const u8) Kind {
        const v = value orelse return .issue;
        if (v.len == 0 or std.ascii.eqlIgnoreCase(v, "issue")) return .issue;
        return if (std.ascii.eqlIgnoreCase(v, "patch")) .patch else .other;
    }
};

/// `X-Review`: what a review says of its revision.
pub const Verdict = enum {
    approve,
    request_changes,
    comment,

    pub fn parse(s: []const u8) ?Verdict {
        for (std.enums.values(Verdict)) |v| if (std.mem.eql(u8, v.text(), s)) return v;
        return null;
    }

    pub fn text(v: Verdict) []const u8 {
        return switch (v) {
            .approve => "approve",
            .request_changes => "request-changes",
            .comment => "comment",
        };
    }
};

/// `X-Review-Side`: the revision's file, or its base's.
pub const Side = enum {
    new,
    old,

    pub fn parse(s: []const u8) ?Side {
        return std.meta.stringToEnum(Side, s);
    }
};

/// `X-Review-Lines`: `12` or `12-14`, counted from 1, both ends included.
pub const Lines = struct {
    first: u32,
    last: u32,

    pub fn parse(s: []const u8) ?Lines {
        const dash = std.mem.findScalar(u8, s, '-') orelse {
            const n = lineNumber(s) orelse return null;
            return .{ .first = n, .last = n };
        };
        const first = lineNumber(s[0..dash]) orelse return null;
        const last = lineNumber(s[dash + 1 ..]) orelse return null;
        return if (first <= last) .{ .first = first, .last = last } else null;
    }

    pub fn count(l: Lines) u32 {
        return l.last - l.first + 1;
    }

    pub fn format(l: Lines, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d}", .{l.first});
        if (l.last != l.first) try w.print("-{d}", .{l.last});
    }
};

/// Far beyond any file git diffs; keeps every sum of two in a `u32`.
pub const max_line: u32 = 1 << 30;

fn lineNumber(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 10 or s[0] == '0') return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    const n = std.fmt.parseInt(u32, s, 10) catch return null;
    return if (n <= max_line) n else null;
}

pub const max_path_bytes = 4096;

/// `X-Review-Path`: a file as git names it from the top of the tree, `/`
/// between its parts. One with a control character, or with a space at
/// either end, can't be a trailer's value: it takes no line comments.
pub fn isPath(s: []const u8) bool {
    if (s.len == 0 or s.len > max_path_bytes) return false;
    if (std.mem.trim(u8, s, " ").len != s.len) return false;
    for (s) |c| if (c < 0x20 or c == 0x7f) return false;
    var parts = std.mem.splitScalar(u8, s, '/');
    while (parts.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    }
    return true;
}

const anchor_prefix = "sha256:";

/// `X-Review-Anchor`: `sha256:<hex>`, the commented lines' `anchorOf`.
pub fn parseAnchor(s: []const u8) ?Sha256 {
    if (!std.mem.startsWith(u8, s, anchor_prefix)) return null;
    return Sha256.parse(s[anchor_prefix.len..]);
}

pub fn anchorText(arena: Allocator, hash: Sha256) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ anchor_prefix, hash.slice() });
}

/// The hash of `lines`: each without its line ending (LF or CR LF), then
/// one LF. So neither a last line without one nor a work tree with CR LF
/// changes it, while any other change does.
pub fn anchorOf(lines: []const []const u8) Sha256 {
    var h: std.crypto.hash.sha2.Sha256 = .init(.{});
    for (lines) |line| {
        const no_lf = if (std.mem.endsWith(u8, line, "\n")) line[0 .. line.len - 1] else line;
        const bare = if (std.mem.endsWith(u8, no_lf, "\r")) no_lf[0 .. no_lf.len - 1] else no_lf;
        h.update(bare);
        h.update("\n");
    }
    return .{ .hex = std.fmt.bytesToHex(h.finalResult(), .lower) };
}

/// `relocate` hashes no more than this for one comment.
const max_search_bytes = 32 << 20;

/// Where the lines `was`, whose `anchorOf` is `hash`, are in another
/// version of the file: as many lines with that hash, those nearest to
/// where they were, before rather than after. Null when they aren't there
/// any more (or not within `max_search_bytes`).
pub fn relocate(lines: []const []const u8, was: Lines, hash: Sha256) ?Lines {
    const n = was.count();
    if (n > lines.len) return null;
    const last_start = lines.len - n; // from 0
    const start = @min(was.first - 1, last_start);
    var budget: usize = max_search_bytes;
    for (0..@max(start, last_start - start) + 1) |away| {
        const at = [2]?usize{
            if (away <= start) start - away else null,
            if (away > 0 and start + away <= last_start) start + away else null,
        };
        for (at) |first| {
            const window = lines[first orelse continue ..][0..n];
            for (window) |line| {
                if (line.len >= budget) return null;
                budget -= line.len + 1;
            }
            if (!std.mem.eql(u8, anchorOf(window).slice(), hash.slice())) continue;
            const from: u32 = @intCast(first.? + 1);
            return .{ .first = from, .last = from + n - 1 };
        }
    }
    return null;
}

const testing = std.testing;

test relocate {
    const lines = [_][]const u8{ "a", "x", "b", "x", "c", "x\r" };
    const x = anchorOf(&.{"x"});
    for ([_][2]u32{ .{ 1, 2 }, .{ 2, 2 }, .{ 3, 2 }, .{ 4, 4 }, .{ 6, 6 }, .{ 99, 6 } }) |c| {
        const at = relocate(&lines, .{ .first = c[0], .last = c[0] }, x).?;
        try testing.expectEqual(Lines{ .first = c[1], .last = c[1] }, at);
    }
    const two = anchorOf(&.{ "b", "x" });
    const pair: Lines = .{ .first = 1, .last = 2 };
    try testing.expectEqual(Lines{ .first = 3, .last = 4 }, relocate(&lines, pair, two).?);
    try testing.expect(relocate(lines[0..3], pair, two) == null);
    try testing.expect(relocate(&.{}, pair, two) == null);
    try testing.expect(relocate(&lines, pair, x) == null);
}

test Kind {
    try testing.expectEqual(Kind.issue, Kind.parse(null));
    try testing.expectEqual(Kind.issue, Kind.parse(""));
    try testing.expectEqual(Kind.issue, Kind.parse("Issue"));
    try testing.expectEqual(Kind.patch, Kind.parse("patch"));
    try testing.expectEqual(Kind.other, Kind.parse("discussion"));
}

test Verdict {
    for (std.enums.values(Verdict)) |v| try testing.expectEqual(v, Verdict.parse(v.text()).?);
    for ([_][]const u8{ "", "Approve", "request_changes", "approve " }) |s| {
        try testing.expect(Verdict.parse(s) == null);
    }
}

test Lines {
    try testing.expectEqual(Lines{ .first = 12, .last = 12 }, Lines.parse("12").?);
    try testing.expectEqual(Lines{ .first = 12, .last = 14 }, Lines.parse("12-14").?);
    try testing.expectEqual(@as(u32, 3), Lines.parse("12-14").?.count());
    for ([_][]const u8{
        "", "0", "-", "1-", "-1", "012", "3-2", "1-2-3", "1 - 2", "+1", "1073741825", "99999999999",
    }) |s| try testing.expect(Lines.parse(s) == null);
    var buf: [32]u8 = undefined;
    for ([_][]const u8{ "7", "7-9" }) |s| {
        try testing.expectEqualStrings(s, try std.fmt.bufPrint(&buf, "{f}", .{Lines.parse(s).?}));
    }
}

test isPath {
    for ([_][]const u8{ "a", "src/a b.zig", "caf\u{e9}", "a\\b", ".github/x", "a..b" }) |p| {
        try testing.expect(isPath(p));
    }
    for ([_][]const u8{
        "", "/a", "a/", "a//b", ".", "../a", "a/./b", " a", "a ", "a\nb", "a\tb", "a\x7f",
    }) |p| try testing.expect(!isPath(p));
}

test anchorOf {
    const hash = anchorOf(&.{ "one", "  two" });
    try testing.expect(hash.eql(Sha256.of("one\n  two\n")));
    try testing.expect(hash.eql(anchorOf(&.{ "one\r\n", "  two\n" })));
    try testing.expect(!hash.eql(anchorOf(&.{ "one", "two" })));
    try testing.expect(!hash.eql(anchorOf(&.{"one  two"})));
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const text = try anchorText(arena_state.allocator(), hash);
    try testing.expect(parseAnchor(text).?.eql(hash));
    try testing.expect(parseAnchor(text[7..]) == null);
    try testing.expect(parseAnchor("sha256:abc") == null);
}
