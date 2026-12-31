//! Images in mirrored text (decision 9 on 39debbe). Here a body or comment
//! links an attachment as `attachment:<uuid>` (format.md §7); on a forge,
//! as a URL the forge serves. `rewriteOut` gives each forge its URLs, and
//! makes an image it has none for a note; `rewriteIn` turns a forge's URLs
//! back into attachment links. `urls` lists the URLs a text links, and
//! `ofForge` says which are images a forge hosts.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ic = @import("../import/contract.zig");
const uuid_fmt = @import("../format/uuid.zig");

const scheme = "attachment:";
const uuid_len = 36;
/// `_(image not mirrored: alt)_<!-- git-issue:image=<uuid> -->`.
const note_open = "_(image not mirrored";
const note_marker = "<!-- git-issue:image=";
const note_close = " -->";

pub const Out = struct {
    context: ?*const anyopaque = null,
    /// The URL there of an attachment; null: none.
    call: *const fn (
        context: ?*const anyopaque,
        arena: Allocator,
        uuid: []const u8,
    ) Allocator.Error!?[]const u8,
};

pub const In = struct {
    context: ?*const anyopaque = null,
    /// The attachment a URL there is; null leaves it.
    call: *const fn (
        context: ?*const anyopaque,
        arena: Allocator,
        url: []const u8,
    ) Allocator.Error!?[]const u8,
};

/// The attachments a text links, in order, each once.
pub fn attachments(arena: Allocator, t: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, t, i, scheme)) |k| {
        i = k + scheme.len;
        const id = uuidAt(t, i) orelse continue;
        const seen = for (out.items) |x| {
            if (std.mem.eql(u8, x, id)) break true;
        } else false;
        if (!seen) try out.append(arena, id);
    }
    return out.items;
}

fn uuidAt(t: []const u8, i: usize) ?[]const u8 {
    if (i + uuid_len > t.len) return null;
    const id = t[i .. i + uuid_len];
    return if (uuid_fmt.isCanonical(id)) id else null;
}

pub fn rewriteOut(arena: Allocator, t: []const u8, out: Out) Allocator.Error![]const u8 {
    if (std.mem.find(u8, t, scheme) == null) return t;
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, t, i, scheme)) |k| {
        const id = uuidAt(t, k + scheme.len) orelse {
            try b.appendSlice(arena, t[i .. k + scheme.len]);
            i = k + scheme.len;
            continue;
        };
        const end = k + scheme.len + uuid_len;
        if (try out.call(out.context, arena, id)) |url| {
            try b.appendSlice(arena, t[i..k]);
            try b.appendSlice(arena, url);
            i = end;
            continue;
        }
        // `![alt](attachment:…)` with nothing to show there: a note, and
        // what it was, hidden, for `rewriteIn` to put back.
        if (imageStart(t, k, end)) |s| if (s >= i) {
            const alt = t[s + 2 .. k - 2];
            try b.appendSlice(arena, t[i..s]);
            try b.appendSlice(arena, note_open);
            if (alt.len > 0) try b.print(arena, ": {s}", .{alt});
            try b.print(arena, ")_" ++ note_marker ++ "{s}" ++ note_close, .{id});
            i = end + 1;
            continue;
        };
        try b.appendSlice(arena, t[i..end]);
        i = end;
    }
    try b.appendSlice(arena, t[i..]);
    return b.items;
}

/// Where `![alt](` starts, for a link at `k` closed at `end`.
fn imageStart(t: []const u8, k: usize, end: usize) ?usize {
    if (k < 4 or end >= t.len or t[end] != ')') return null;
    if (!std.mem.eql(u8, t[k - 2 .. k], "](")) return null;
    var s = k - 2;
    while (s > 0) : (s -= 1) {
        const c = t[s - 1];
        if (c == '\n' or c == ']') return null;
        if (c == '[') break;
    } else return null;
    if (s < 2 or t[s - 2] != '!') return null;
    return s - 2;
}

/// A URL a text links: as a Markdown target or an HTML `src`/`href`.
const Span = struct { start: usize, end: usize };

fn nextUrl(t: []const u8, from: usize) ?Span {
    var best: ?Span = null;
    for ([_][]const u8{ "](", "src=\"", "href=\"" }) |open| {
        var i = from;
        while (std.mem.findPos(u8, t, i, open)) |k| {
            const s = k + open.len;
            i = s;
            if (!std.mem.startsWith(u8, t[s..], "https://") and
                !std.mem.startsWith(u8, t[s..], "http://")) continue;
            const stop: []const u8 = if (open[0] == ']') ") \t\r\n" else "\" \t\r\n";
            var e = s;
            while (e < t.len and std.mem.findScalar(u8, stop, t[e]) == null) e += 1;
            if (best == null or s < best.?.start) best = .{ .start = s, .end = e };
            break;
        }
    }
    return best;
}

pub fn urls(arena: Allocator, t: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (nextUrl(t, i)) |sp| {
        try out.append(arena, t[sp.start..sp.end]);
        i = sp.end;
    }
    return out.items;
}

/// A forge's URLs as attachment links, and `rewriteOut`'s notes as the
/// links they were: an edit there brings back the hub's text, not notes.
pub fn rewriteIn(arena: Allocator, text: []const u8, in: In) Allocator.Error![]const u8 {
    const t = try restoreNotes(arena, text);
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var changed = t.ptr != text.ptr;
    while (nextUrl(t, i)) |sp| {
        try b.appendSlice(arena, t[i..sp.start]);
        const url = t[sp.start..sp.end];
        if (try in.call(in.context, arena, url)) |id| {
            try b.print(arena, scheme ++ "{s}", .{id});
            changed = true;
        } else try b.appendSlice(arena, url);
        i = sp.end;
    }
    if (!changed) return t;
    try b.appendSlice(arena, t[i..]);
    return b.items;
}

/// Whether `t` has a note `rewriteOut` wrote, which `rewriteIn` restores.
pub fn hasNote(t: []const u8) bool {
    return std.mem.find(u8, t, note_marker) != null;
}

/// Each note `rewriteOut` wrote as `![alt](attachment:<uuid>)` again. A
/// marker whose note was edited away goes with it.
fn restoreNotes(arena: Allocator, t: []const u8) Allocator.Error![]const u8 {
    if (std.mem.find(u8, t, note_marker) == null) return t;
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.findPos(u8, t, i, note_marker)) |k| {
        const at = k + note_marker.len;
        const id = uuidAt(t, at) orelse {
            try b.appendSlice(arena, t[i..at]);
            i = at;
            continue;
        };
        const end = at + uuid_len;
        if (!std.mem.startsWith(u8, t[end..], note_close)) {
            try b.appendSlice(arena, t[i..end]);
            i = end;
            continue;
        }
        const before = t[i..k];
        var keep = before;
        var alt: ?[]const u8 = null;
        if (std.mem.endsWith(u8, before, ")_")) if (std.mem.findLast(u8, before, note_open)) |s| {
            const inner = before[s + note_open.len .. before.len - 2];
            if (inner.len == 0) {
                alt = "";
            } else if (std.mem.startsWith(u8, inner, ": ")) alt = inner[2..];
            if (alt != null) keep = before[0..s];
        };
        try b.appendSlice(arena, keep);
        if (alt) |x| try b.print(arena, "![{s}](" ++ scheme ++ "{s})", .{ x, id });
        i = end + note_close.len;
    }
    try b.appendSlice(arena, t[i..]);
    return b.items;
}

/// An image the forge hosts for its issues.
pub fn ofForge(r: ic.Repository, url: []const u8) bool {
    var rest = url;
    if (std.mem.find(u8, rest, "://")) |p| rest = rest[p + 3 ..] else return false;
    const slash = std.mem.findScalar(u8, rest, '/') orelse return false;
    const host = rest[0..slash];
    const path = rest[slash..];
    return switch (r.forge) {
        .github => (std.ascii.eqlIgnoreCase(host, r.host) and
            std.mem.startsWith(u8, path, "/user-attachments/assets/")) or
            std.ascii.eqlIgnoreCase(host, "user-images.githubusercontent.com") or
            std.ascii.eqlIgnoreCase(host, "private-user-images.githubusercontent.com"),
        .gitea, .forgejo => std.ascii.eqlIgnoreCase(host, r.host) and
            std.mem.find(u8, path, "/attachments/") != null,
    };
}

/// The attachment among `here` a URL shows, for a reader without
/// the mirror's state (which `known` is, url to UUID): a URL in it; a link
/// to the bytes in the repository's LFS (its last part `<uuid>.<ext>`, as
/// `rewriteOut` writes them); or an image a forge hosts that a mirror
/// downloaded, named by the URL's last part (`nameOf`). Null: none.
pub fn attachmentFor(
    url: []const u8,
    known: []const Known,
    here: []const Named,
) ?[]const u8 {
    for (known) |k| if (std.mem.eql(u8, k.url, url)) {
        for (here) |a| if (std.mem.eql(u8, a.id, k.uuid)) return a.id;
    };
    if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://"))
        return null;
    const name = nameOf(url);
    if (name.len > uuid_len and name[uuid_len] == '.') {
        if (uuidAt(name, 0)) |id| for (here) |a| {
            if (std.ascii.eqlIgnoreCase(a.id, id)) return a.id;
        };
    }
    if (!hostedImage(url)) return null;
    for (here) |a| if (std.mem.eql(u8, a.name, name)) return a.id;
    return null;
}

/// A mirror's record: the attachment a forge's URL is.
pub const Known = struct { uuid: []const u8, url: []const u8 };
pub const Named = struct { id: []const u8, name: []const u8 };

/// An image some forge hosts for issues, whichever forge: GitHub's
/// attachments (on github.com or an Enterprise host) and its image hosts,
/// Gitea's and Forgejo's `/attachments/` (Codeberg's too).
pub fn hostedImage(url: []const u8) bool {
    var rest = url;
    if (std.mem.find(u8, rest, "://")) |p| rest = rest[p + 3 ..] else return false;
    const slash = std.mem.findScalar(u8, rest, '/') orelse return false;
    const host = rest[0..slash];
    const path = rest[slash..];
    return std.mem.startsWith(u8, path, "/user-attachments/assets/") or
        std.mem.find(u8, path, "/attachments/") != null or
        std.ascii.eqlIgnoreCase(host, "user-images.githubusercontent.com") or
        std.ascii.eqlIgnoreCase(host, "private-user-images.githubusercontent.com");
}

test attachmentFor {
    const named = [_]Named{
        .{ .id = id_a, .name = "ea5d8783-c491-48a4-a733-92957174c24d" },
        .{ .id = id_b, .name = "image.png" },
    };
    const gh = "https://github.com/user-attachments/assets/ea5d8783-c491-48a4-a733-92957174c24d";
    try testing.expectEqualStrings(id_a, attachmentFor(gh, &.{}, &named).?);
    // Codeberg, Forgejo, Gitea.
    try testing.expectEqualStrings(
        id_b,
        attachmentFor("https://codeberg.org/o/r/attachments/image.png", &.{}, &named).?,
    );
    // A link to the LFS bytes, any host.
    const raw = "https://github.com/o/r/raw/0123abcd/" ++ id_b ++ ".png";
    try testing.expectEqualStrings(id_b, attachmentFor(raw, &.{}, &named).?);
    // Not a forge's image: no guess by name.
    try testing.expectEqual(null, attachmentFor("https://example.com/image.png", &.{}, &named));
    // The mirror's record wins, for any URL.
    const known = [_]Known{.{ .uuid = id_b, .url = "https://example.com/x" }};
    try testing.expectEqualStrings(id_b, attachmentFor("https://example.com/x", &known, &named).?);
    // A record of an attachment the issue hasn't: none.
    const other = [_]Known{.{ .uuid = id_b, .url = gh }};
    try testing.expectEqualStrings(id_a, attachmentFor(gh, &other, named[0..1]).?);
    try testing.expectEqual(null, attachmentFor("attachment:x", &.{}, &named));
}

/// The name a download gets: the URL's last part, or "image".
pub fn nameOf(url: []const u8) []const u8 {
    var u = url;
    if (std.mem.findScalar(u8, u, '?')) |q| u = u[0..q];
    const s = std.mem.findScalarLast(u8, u, '/') orelse return "image";
    const n = u[s + 1 ..];
    return if (n.len == 0 or n.len > 200) "image" else n;
}

const testing = std.testing;
const id_a = "5b0c4e0e-2b8a-4f5e-9d39-6c1c1f0f2a77";
const id_b = "6c1d5f1f-3c9b-4a6f-8e4a-7d2d2a1a3b88";

fn testOut(_: ?*const anyopaque, _: Allocator, uuid: []const u8) Allocator.Error!?[]const u8 {
    return if (std.mem.eql(u8, uuid, id_a)) "https://x.org/a.png" else null;
}

fn testIn(_: ?*const anyopaque, _: Allocator, url: []const u8) Allocator.Error!?[]const u8 {
    return if (std.mem.eql(u8, url, "https://x.org/a.png")) id_a else null;
}

test "out and back" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const here = "See ![shot](attachment:" ++ id_a ++ ") and ![](attachment:" ++ id_b ++
        "), [file](attachment:" ++ id_b ++ ")";
    const got = try attachments(a, here);
    try testing.expectEqual(@as(usize, 2), got.len);
    const there = try rewriteOut(a, here, .{ .call = testOut });
    try testing.expectEqualStrings(
        "See ![shot](https://x.org/a.png) and _(image not mirrored)_" ++
            "<!-- git-issue:image=" ++ id_b ++ " -->, [file](attachment:" ++ id_b ++ ")",
        there,
    );
    // Back in, the note is the link it was, with or without its alt.
    try testing.expectEqualStrings(here, try rewriteIn(a, there, .{ .call = testIn }));
    const noted = "![a_)_b](attachment:" ++ id_b ++ ")";
    const out = try rewriteOut(a, noted, .{ .call = testOut });
    try testing.expectEqualStrings(noted, try rewriteIn(a, out, .{ .call = testIn }));
    // Its note edited away there: the marker goes too.
    try testing.expectEqualStrings("Gone.", try rewriteIn(
        a,
        "Gone.<!-- git-issue:image=" ++ id_b ++ " -->",
        .{ .call = testIn },
    ));
    const t = "![shot](https://x.org/a.png) <img src=\"https://x.org/a.png\">";
    const back = try rewriteIn(a, t, .{ .call = testIn });
    try testing.expectEqualStrings(
        "![shot](attachment:" ++ id_a ++ ") <img src=\"attachment:" ++ id_a ++ "\">",
        back,
    );
    const us = try urls(a, "a ![x](https://h/1.png) <img src=\"https://h/2\"> [l](https://h/3)");
    try testing.expectEqual(@as(usize, 3), us.len);
    try testing.expectEqualStrings("https://h/2", us[1]);
}

test ofForge {
    const gh = try ic.Repository.parse("github:o/r");
    try testing.expect(ofForge(gh, "https://github.com/user-attachments/assets/abc"));
    try testing.expect(!ofForge(gh, "https://github.com/o/r/blob/main/x.png"));
    const cb: ic.Repository = .{
        .forge = .forgejo,
        .host = "codeberg.org",
        .owner = "o",
        .name = "r",
    };
    try testing.expect(ofForge(cb, "https://codeberg.org/o/r/attachments/1f2e"));
    try testing.expect(!ofForge(cb, "https://example.org/attachments/1f2e"));
    try testing.expectEqualStrings("1f2e", nameOf("https://codeberg.org/attachments/1f2e?x=1"));
}
