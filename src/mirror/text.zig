//! The text a mirror writes around a body or a comment it posts for
//! someone else: a hidden marker naming the hub's issue or comment, a line
//! saying who wrote it and where, and for issues a footer with the other
//! forges' links. `strip` takes them off again, so they never become text
//! in the hub and don't pile up when text goes round.
//!
//! ```
//! <!-- git-issue:issue=8a1c…-uuid -->
//! _Opened by **Ada Lovelace** on GitHub: https://github.com/acme/app/issues/12_
//!
//! The body as written.
//!
//! <!-- git-issue:links -->
//! _Also on GitHub: https://github.com/acme/app/issues/12_
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;

const marker_open = "<!-- git-issue:";
const marker_close = " -->";
const links_marker = "<!-- git-issue:links -->";

pub const Origin = struct {
    /// "GitHub".
    forge: []const u8,
    /// Of the original issue or comment there.
    url: []const u8,
};

pub const Link = struct { forge: []const u8, url: []const u8 };

pub const IssueText = struct {
    uuid: []const u8,
    author: []const u8,
    origin: ?Origin = null,
    body: []const u8,
    links: []const Link = &.{},
};

pub const CommentText = struct {
    /// The hub comment's commit, hex.
    oid: []const u8,
    author: []const u8,
    origin: ?Origin = null,
    text: []const u8,
};

pub fn issueBody(arena: Allocator, t: IssueText) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    writeIssue(w, t) catch return error.OutOfMemory;
    return aw.written();
}

fn writeIssue(w: *std.Io.Writer, t: IssueText) std.Io.Writer.Error!void {
    try w.print(marker_open ++ "issue={s}" ++ marker_close ++ "\n", .{t.uuid});
    if (t.origin) |o|
        try w.print("_Opened by **{f}** on {s}: {s}_\n", .{ md(t.author), o.forge, o.url })
    else
        try w.print("_Opened by **{f}**_\n", .{md(t.author)});
    const body = std.mem.trim(u8, t.body, " \t\r\n");
    if (body.len > 0) try w.print("\n{s}\n", .{body});
    if (t.links.len > 0) {
        try w.writeAll("\n" ++ links_marker ++ "\n_Also on ");
        for (t.links, 0..) |l, n| {
            if (n > 0) try w.writeAll(" · ");
            try w.print("{s}: {s}", .{ l.forge, l.url });
        }
        try w.writeAll("_\n");
    }
}

pub fn commentBody(arena: Allocator, t: CommentText) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    writeComment(w, t) catch return error.OutOfMemory;
    return aw.written();
}

fn writeComment(w: *std.Io.Writer, t: CommentText) std.Io.Writer.Error!void {
    try w.print(marker_open ++ "comment={s}" ++ marker_close ++ "\n", .{t.oid});
    if (t.origin) |o|
        try w.print("_**{f}** wrote on {s} ({s}):_\n", .{ md(t.author), o.forge, o.url })
    else
        try w.print("_**{f}** wrote:_\n", .{md(t.author)});
    try w.print("\n{s}\n", .{std.mem.trim(u8, t.text, " \t\r\n")});
}

/// An issue's description as its author sends it from their clone: the
/// marker names the issue's UUID, so the hub takes it under that one.
pub fn sentIssue(
    arena: Allocator,
    uuid: []const u8,
    body: []const u8,
) Allocator.Error![]const u8 {
    const b = std.mem.trim(u8, body, " \t\r\n");
    const fmt = marker_open ++ "issue={s}" ++ marker_close ++ "\n\n{s}";
    return std.fmt.allocPrint(arena, fmt, .{ uuid, b });
}

/// A comment as its author sends it from their clone: the marker names
/// its commit there.
pub fn sentComment(
    arena: Allocator,
    oid: []const u8,
    body: []const u8,
) Allocator.Error![]const u8 {
    const b = std.mem.trim(u8, body, " \t\r\n");
    const fmt = marker_open ++ "comment={s}" ++ marker_close ++ "\n\n{s}";
    return std.fmt.allocPrint(arena, fmt, .{ oid, b });
}

pub const Marker = union(enum) {
    issue: []const u8,
    comment: []const u8,
};

pub const Stripped = struct {
    /// What the text says it is a copy of; null for text nobody mirrored.
    marker: ?Marker,
    text: []const u8,
};

/// The text without what `issueBody` or `commentBody` put around it.
/// Text without a marker comes back as it is, trimmed.
pub fn strip(text: []const u8) Stripped {
    var rest = std.mem.trimStart(u8, text, " \t\r\n");
    const plain: Stripped = .{ .marker = null, .text = std.mem.trim(u8, text, " \t\r\n") };
    if (!std.mem.startsWith(u8, rest, marker_open)) return plain;
    const end = std.mem.find(u8, rest, marker_close) orelse return plain;
    const inner = rest[marker_open.len..end];
    const marker: Marker = if (std.mem.startsWith(u8, inner, "issue="))
        .{ .issue = inner["issue=".len..] }
    else if (std.mem.startsWith(u8, inner, "comment="))
        .{ .comment = inner["comment=".len..] }
    else
        return plain;
    rest = rest[end + marker_close.len ..];
    rest = std.mem.trimStart(u8, rest, "\r\n");
    // The header line: one line in underscores.
    if (std.mem.startsWith(u8, rest, "_")) {
        const nl = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        rest = rest[@min(rest.len, nl + 1)..];
    }
    if (std.mem.find(u8, rest, links_marker)) |at| rest = rest[0..at];
    return .{ .marker = marker, .text = std.mem.trim(u8, rest, " \t\r\n") };
}

/// The text without a leading marker, all else kept: someone else's
/// text that carries one (copied from a copy, or claiming to be one).
pub fn withoutMarker(text: []const u8) []const u8 {
    const rest = std.mem.trimStart(u8, text, " \t\r\n");
    if (!std.mem.startsWith(u8, rest, marker_open)) return text;
    const end = std.mem.find(u8, rest, marker_close) orelse return text;
    return std.mem.trimStart(u8, rest[end + marker_close.len ..], " \t\r\n");
}

/// The links footer of a body: what follows its marker, or "".
pub fn footerOf(t: []const u8) []const u8 {
    const at = std.mem.find(u8, t, links_marker) orelse return "";
    return std.mem.trim(u8, t[at..], " \t\r\n");
}

fn md(s: []const u8) Markdown {
    return .{ .s = s };
}

/// A name in `**…**`: what would end or change the emphasis is escaped.
const Markdown = struct {
    s: []const u8,
    pub fn format(m: Markdown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (m.s) |c| switch (c) {
            '*', '_', '`', '[', ']', '<', '>', '\\', '#' => try w.print("\\{c}", .{c}),
            '\r', '\n' => try w.writeByte(' '),
            else => try w.writeByte(c),
        };
    }
};

const testing = std.testing;

test "issue body: render and strip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const body = try issueBody(a, .{
        .uuid = "8a1c0000-0000-4000-8000-000000000002",
        .author = "Ada *the* Lovelace",
        .origin = .{ .forge = "GitHub", .url = "https://github.com/acme/app/issues/12" },
        .body = "It crashes.\n\n_Every_ time.\n",
        .links = &.{.{ .forge = "GitHub", .url = "https://github.com/acme/app/issues/12" }},
    });
    try testing.expectEqualStrings(
        "<!-- git-issue:issue=8a1c0000-0000-4000-8000-000000000002 -->\n" ++
            "_Opened by **Ada \\*the\\* Lovelace** on GitHub: " ++
            "https://github.com/acme/app/issues/12_\n" ++
            "\nIt crashes.\n\n_Every_ time.\n" ++
            "\n<!-- git-issue:links -->\n_Also on GitHub: https://github.com/acme/app/issues/12_\n",
        body,
    );
    const s = strip(body);
    try testing.expectEqualStrings("8a1c0000-0000-4000-8000-000000000002", s.marker.?.issue);
    try testing.expectEqualStrings("It crashes.\n\n_Every_ time.", s.text);
    // No body, no links.
    const bare = try issueBody(a, .{ .uuid = "u", .author = "Bob", .body = "" });
    try testing.expectEqualStrings("", strip(bare).text);
}

test "comment body: render and strip; plain text stays" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try commentBody(a, .{ .oid = "0123abcd", .author = "Bob", .text = "Same here" });
    try testing.expectEqualStrings(
        "<!-- git-issue:comment=0123abcd -->\n_**Bob** wrote:_\n\nSame here\n",
        c,
    );
    const s = strip(c);
    try testing.expectEqualStrings("0123abcd", s.marker.?.comment);
    try testing.expectEqualStrings("Same here", s.text);
    const plain = strip("_emphasis_ first\n\nand more");
    try testing.expect(plain.marker == null);
    try testing.expectEqualStrings("_emphasis_ first\n\nand more", plain.text);
}
