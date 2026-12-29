//! The text a mirror writes around a body or a comment it posts for
//! someone else: a hidden marker naming the hub's issue or comment, and a
//! line saying who wrote it, where, and for issues where else it is.
//! `strip` takes them off again, so they never become text in the hub and
//! don't pile up when text goes round.
//!
//! ```
//! <!-- git-issue:issue=8a1c…-uuid -->
//! _Opened by **Ada Lovelace** on [GitHub #12](https://github.com/acme/app/issues/12)_
//!
//! The body as written.
//! ```
//!
//! With more forges the line goes on ` · also on [Gitea #7](…)`; for an
//! issue opened in git, `_Opened by **Ada Lovelace** · also on […](…)_`.
//! A comment's: `_**Bob** wrote on [GitHub](…#issuecomment-3):_`.

const std = @import("std");
const Allocator = std.mem.Allocator;

const marker_open = "<!-- git-issue:";
const marker_close = " -->";
/// What copies made before the one-line header ended with: cut by `strip`.
const links_marker = "<!-- git-issue:links -->";

/// An issue or a comment on a forge.
pub const Link = struct {
    /// "GitHub", "Codeberg".
    forge: []const u8,
    /// The issue's number there; null for a comment.
    number: ?u64 = null,
    url: []const u8,

    pub fn format(l: Link, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("[{s}", .{l.forge});
        if (l.number) |n| try w.print(" #{d}", .{n});
        try w.print("]({s})", .{l.url});
    }
};

/// Where it was written.
pub const Origin = Link;

pub const IssueText = struct {
    uuid: []const u8,
    author: []const u8,
    origin: ?Origin = null,
    body: []const u8,
    /// Its copies on the other forges; the origin's is left out.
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
    try w.print("_Opened by **{f}**", .{md(t.author)});
    if (t.origin) |o| try w.print(" on {f}", .{o});
    var also: usize = 0;
    for (t.links) |l| {
        if (t.origin) |o| if (std.mem.eql(u8, o.url, l.url)) continue;
        try w.writeAll(if (also == 0) " · also on " else ", ");
        try w.print("{f}", .{l});
        also += 1;
    }
    try w.writeAll("_\n");
    const body = std.mem.trim(u8, t.body, " \t\r\n");
    if (body.len > 0) try w.print("\n{s}\n", .{body});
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
        try w.print("_**{f}** wrote on {f}:_\n", .{ md(t.author), o })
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
    // More markers are someone else's claims (ours has one): gone, with
    // the header after each, as `withoutMarker` takes them: both read the
    // same text.
    rest = withoutMarker(rest);
    // Only where those copies had it: on its own line, the footer's one
    // line after it, the end.
    if (std.mem.findLast(u8, rest, links_marker)) |at| {
        const after = std.mem.trim(u8, rest[at + links_marker.len ..], " \t\r\n");
        const own_line = at == 0 or rest[at - 1] == '\n';
        const footer = after.len == 0 or
            (after[0] == '_' and std.mem.findScalar(u8, after, '\n') == null);
        if (own_line and footer) rest = rest[0..at];
    }
    return .{ .marker = marker, .text = std.mem.trim(u8, rest, " \t\r\n") };
}

/// The text without its leading markers, all else kept: someone else's
/// text that carries them (copied from a copy, or claiming to be one).
/// Every one goes: a second behind the first would claim it again. A
/// copy's header line right after one goes too, as in a copy.
pub fn withoutMarker(text: []const u8) []const u8 {
    var out = text;
    // Each pass takes at least a marker's bytes: done in text.len passes.
    while (true) {
        const rest = std.mem.trimStart(u8, out, " \t\r\n");
        if (!std.mem.startsWith(u8, rest, marker_open)) return out;
        const end = std.mem.find(u8, rest, marker_close) orelse return out;
        const after = rest[end + marker_close.len ..];
        const h = headerAfter(after);
        out = std.mem.trimStart(u8, if (h) |x| after[x.end..] else after, " \t\r\n");
    }
}

/// The line a copy says who wrote it and where on: a mirror rewrites the
/// copy when it changes (a new forge's link). "" for text nobody mirrored,
/// and for what its author sent (`sentIssue`).
pub fn headerOf(t: []const u8) []const u8 {
    const rest = std.mem.trimStart(u8, t, " \t\r\n");
    if (!std.mem.startsWith(u8, rest, marker_open)) return "";
    const end = std.mem.find(u8, rest, marker_close) orelse return "";
    const h = headerAfter(rest[end + marker_close.len ..]) orelse return "";
    return h.line;
}

const Header = struct {
    line: []const u8,
    /// Where the text after it starts.
    end: usize,
};

/// The header right after a marker: on the next line, in underscores.
/// What an author sends has a blank line there, so their own first line
/// stays theirs, `_emphasis_` or not.
fn headerAfter(rest: []const u8) ?Header {
    const start: usize = if (std.mem.startsWith(u8, rest, "\r\n"))
        2
    else if (std.mem.startsWith(u8, rest, "\n")) 1 else return null;
    if (!std.mem.startsWith(u8, rest[start..], "_")) return null;
    const nl = std.mem.findScalarPos(u8, rest, start, '\n') orelse rest.len;
    return .{
        .line = std.mem.trimEnd(u8, rest[start..nl], " \t\r"),
        .end = @min(rest.len, nl + 1),
    };
}

fn md(s: []const u8) Markdown {
    return .{ .s = s };
}

/// A name in `**…**`: what would end or change the emphasis is escaped,
/// and `@` is followed by a zero-width space: `@ada` in a name pings
/// nobody (a forge's mention needs a login character right after `@`).
const Markdown = struct {
    s: []const u8,
    pub fn format(m: Markdown, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (m.s) |c| switch (c) {
            '*', '_', '`', '[', ']', '<', '>', '\\', '#' => try w.print("\\{c}", .{c}),
            '@' => try w.writeAll("@\u{200B}"),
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
    const gh: Link = .{
        .forge = "GitHub",
        .number = 12,
        .url = "https://github.com/acme/app/issues/12",
    };
    const body = try issueBody(a, .{
        .uuid = "8a1c0000-0000-4000-8000-000000000002",
        .author = "Ada *the* Lovelace",
        .origin = gh,
        .body = "It crashes.\n\n_Every_ time.\n",
        .links = &.{gh},
    });
    try testing.expectEqualStrings(
        "<!-- git-issue:issue=8a1c0000-0000-4000-8000-000000000002 -->\n" ++
            "_Opened by **Ada \\*the\\* Lovelace** on " ++
            "[GitHub #12](https://github.com/acme/app/issues/12)_\n" ++
            "\nIt crashes.\n\n_Every_ time.\n",
        body,
    );
    const s = strip(body);
    try testing.expectEqualStrings("8a1c0000-0000-4000-8000-000000000002", s.marker.?.issue);
    try testing.expectEqualStrings("It crashes.\n\n_Every_ time.", s.text);
    try testing.expectEqualStrings(
        "_Opened by **Ada \\*the\\* Lovelace** on " ++
            "[GitHub #12](https://github.com/acme/app/issues/12)_",
        headerOf(body),
    );
    // No body, no links.
    const bare = try issueBody(a, .{ .uuid = "u", .author = "Bob", .body = "" });
    try testing.expectEqualStrings("", strip(bare).text);
    try testing.expectEqualStrings("", headerOf("plain text"));
}

test "issue body: the other copies; opened in git" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const gh: Link = .{ .forge = "GitHub", .number = 12, .url = "https://github.com/12" };
    const gt: Link = .{ .forge = "Gitea", .number = 7, .url = "https://gitea.com/7" };
    const cb: Link = .{ .forge = "Codeberg", .number = 3, .url = "https://codeberg.org/3" };
    try testing.expectEqualStrings(
        "<!-- git-issue:issue=u -->\n_Opened by **Ada** on [GitHub #12](" ++ gh.url ++
            ") · also on [Gitea #7](" ++ gt.url ++ ")_\n\nHi\n",
        try issueBody(a, .{ .uuid = "u", .author = "Ada", .origin = gh, .body = "Hi", .links = &.{
            gh, gt,
        } }),
    );
    try testing.expectEqualStrings(
        "<!-- git-issue:issue=u -->\n_Opened by **Ada** · also on [Codeberg #3](" ++ cb.url ++
            "), [Gitea #7](" ++ gt.url ++ ")_\n",
        try issueBody(a, .{ .uuid = "u", .author = "Ada", .body = "", .links = &.{ cb, gt } }),
    );
}

test "sent text: the author's first line stays, in underscores or not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const sent = try sentIssue(a, "u", "_Urgent_: it crashes.\nAgain.");
    try testing.expectEqualStrings("u", strip(sent).marker.?.issue);
    try testing.expectEqualStrings("_Urgent_: it crashes.\nAgain.", strip(sent).text);
    try testing.expectEqualStrings("", headerOf(sent));
}

test "issue body: a copy from before the one-line header loses its footer" {
    const old = "<!-- git-issue:issue=u -->\n_Opened by **Ada** on GitHub: https://x/12_\n\n" ++
        "Hi\n\n<!-- git-issue:links -->\n_Also on GitHub: https://x/12_\n";
    try testing.expectEqualStrings("Hi", strip(old).text);
}

test "withoutMarker: every leading marker goes" {
    try testing.expectEqualStrings("Mine.", withoutMarker(
        "<!-- git-issue:issue=decoy -->\n\n <!-- git-issue:issue=u -->\nMine.",
    ));
    try testing.expectEqualStrings("Plain <!-- git-issue:issue=u -->", withoutMarker(
        "Plain <!-- git-issue:issue=u -->",
    ));
    try testing.expectEqualStrings("<!-- git-issue:open", withoutMarker("<!-- git-issue:open"));
    // strip reads the same text, under the first marker.
    const two = strip("<!-- git-issue:issue=decoy -->\n<!-- git-issue:comment=c -->\nMine.");
    try testing.expectEqualStrings("decoy", two.marker.?.issue);
    try testing.expectEqualStrings("Mine.", two.text);
    // A header line after the last marker: gone in both, as in a copy.
    const header = "<!-- git-issue:issue=u -->\n_Opened by **eve**_\nMine.";
    try testing.expectEqualStrings("Mine.", withoutMarker(header));
    try testing.expectEqualStrings("Mine.", strip(header).text);
    const decoy = "<!-- git-issue:issue=d -->\n<!-- git-issue:issue=u -->\n_x_\nMine.";
    try testing.expectEqualStrings("Mine.", withoutMarker(decoy));
    try testing.expectEqualStrings("Mine.", strip(decoy).text);
    // A header after each decoy: the real marker behind them goes too.
    const decoys = "<!-- git-issue:issue=d -->\n_x_\n<!-- git-issue:issue=e -->\n_y_\n" ++
        "<!-- git-issue:issue=u -->\nMine.";
    try testing.expectEqualStrings("Mine.", withoutMarker(decoys));
    try testing.expectEqualStrings("Mine.", strip(decoys).text);
    try testing.expectEqualStrings("d", strip(decoys).marker.?.issue);
    // What an author sends has a blank line there: their first line stays.
    const sent = "<!-- git-issue:issue=u -->\n\n_Mine_ too.";
    try testing.expectEqualStrings("_Mine_ too.", withoutMarker(sent));
    try testing.expectEqualStrings("_Mine_ too.", strip(sent).text);
}

test "issue body: a links marker of the author's own stays" {
    const t = "<!-- git-issue:issue=u -->\n_Opened by **Ada**_\n\n" ++
        "Write <!-- git-issue:links --> to see it.\n\nAnd more.\n";
    try testing.expectEqualStrings(
        "Write <!-- git-issue:links --> to see it.\n\nAnd more.",
        strip(t).text,
    );
    const own_line = "<!-- git-issue:issue=u -->\n\nA\n<!-- git-issue:links -->\nB\n\nC";
    try testing.expectEqualStrings("A\n<!-- git-issue:links -->\nB\n\nC", strip(own_line).text);
}

test "attribution: @ in a name mentions nobody" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try commentBody(a, .{ .oid = "0123abcd", .author = "@ada", .text = "Hi" });
    try testing.expectEqualStrings(
        "<!-- git-issue:comment=0123abcd -->\n_**@\u{200B}ada** wrote:_\n\nHi\n",
        c,
    );
    try testing.expectEqualStrings("Hi", strip(c).text);
}

test "comment body: render and strip; plain text stays" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const from: Link = .{ .forge = "GitHub", .url = "https://github.com/a/b#issuecomment-3" };
    try testing.expectEqualStrings(
        "<!-- git-issue:comment=0123abcd -->\n_**Bob** wrote on [GitHub](" ++ from.url ++
            "):_\n\nSame here\n",
        try commentBody(a, .{
            .oid = "0123abcd",
            .author = "Bob",
            .origin = from,
            .text = "Same here",
        }),
    );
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
