//! `#12` in bodies and comments, from one numbering to another. Issue
//! numbers differ between forges (pull requests use numbers too), so a
//! mirror rewrites them: on push from this repository's numbers to the
//! forge's, on pull from the forge's to this repository's. A reference to
//! an issue the other side doesn't have becomes a full URL, so it never
//! points at the wrong one. Code spans, fenced code blocks and URLs are
//! left alone, as are `owner/repo#12` and `&#12;`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What `#n` becomes: a number there, or a text (a URL); null leaves it.
pub const Target = union(enum) { number: u64, text: []const u8 };

pub const Map = struct {
    context: ?*const anyopaque = null,
    call: *const fn (context: ?*const anyopaque, arena: Allocator, n: u64) Allocator.Error!?Target,
};

/// What `@login` becomes (`@ada-l`, or `ada (GitHub)`); null leaves it.
pub const Mentions = struct {
    context: ?*const anyopaque = null,
    call: *const fn (
        context: ?*const anyopaque,
        arena: Allocator,
        login: []const u8,
    ) Allocator.Error!?[]const u8,
};

pub fn rewrite(arena: Allocator, t: []const u8, map: Map) Allocator.Error![]const u8 {
    return rewriteAll(arena, t, map, null);
}

/// `#n` with `numbers`, and `@login` with `mentions` when given.
pub fn rewriteAll(
    arena: Allocator,
    t: []const u8,
    numbers: ?Map,
    mentions: ?Mentions,
) Allocator.Error![]const u8 {
    const hashes = numbers != null and std.mem.findScalar(u8, t, '#') != null;
    const ats = mentions != null and std.mem.findScalar(u8, t, '@') != null;
    if (!hashes and !ats) return t;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var open: ?Fence = null;
    var line_start = true;
    while (i < t.len) {
        const c = t[i];
        if (line_start) if (fenceAt(t[i..])) |f| {
            // Closed by the same kind, at least as long, with nothing after.
            if (open) |o| {
                if (f.char == o.char and f.len >= o.len and f.bare) open = null;
            } else if (f.opens) open = f;
            if (open != null or f.bare or f.opens) {
                // The fence line itself, as it is.
                const nl = std.mem.findScalarPos(u8, t, i, '\n') orelse t.len;
                const end = @min(t.len, nl + 1);
                try out.appendSlice(arena, t[i..end]);
                i = end;
                continue;
            }
        };
        line_start = c == '\n';
        if (open != null) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (c == '`') {
            // A code span up to the same run of backticks; without one, the
            // run is text.
            var run: usize = 0;
            while (i + run < t.len and t[i + run] == '`') run += 1;
            const end = spanEnd(t, i + run, run) orelse i + run;
            try out.appendSlice(arena, t[i..end]);
            i = end;
            continue;
        }
        const mention = ats and c == '@' and i + 1 < t.len and isLoginChar(t[i + 1]);
        if (mention and boundaryBefore(t, i) and !inUrl(t, i)) {
            var end = i + 1;
            while (end < t.len and isLoginChar(t[end])) end += 1;
            // `[bot]` belongs to the login.
            if (std.mem.startsWith(u8, t[end..], "[bot]")) end += "[bot]".len;
            const login = std.mem.trimEnd(u8, t[i + 1 .. end], "-");
            if (try mentions.?.call(mentions.?.context, arena, login)) |x| {
                try out.appendSlice(arena, x);
                i += 1 + login.len;
                continue;
            }
        }
        if (hashes and c == '#' and i + 1 < t.len and std.ascii.isDigit(t[i + 1]) and
            boundaryBefore(t, i))
        {
            var end = i + 1;
            while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
            const after_ok = end == t.len or !(std.ascii.isAlphanumeric(t[end]) or t[end] == '_');
            if (after_ok and !inUrl(t, i)) {
                const n = std.fmt.parseInt(u64, t[i + 1 .. end], 10) catch 0;
                if (n > 0) if (try numbers.?.call(numbers.?.context, arena, n)) |target| {
                    switch (target) {
                        .number => |m| try out.print(arena, "#{d}", .{m}),
                        .text => |x| try out.appendSlice(arena, x),
                    }
                    i = end;
                    continue;
                };
            }
        }
        try out.append(arena, c);
        i += 1;
    }
    return out.items;
}

const Fence = struct {
    char: u8,
    len: usize,
    /// Nothing but blanks after it: it can close a block.
    bare: bool,
    /// It can open one: a backtick fence's info has no backtick.
    opens: bool,
};

/// A fence starting the line: blanks, then 3 or more ` or ~. Indented
/// any way: in a list item a code block sits 4 or more in.
fn fenceAt(line: []const u8) ?Fence {
    var k: usize = 0;
    while (k < line.len and (line[k] == ' ' or line[k] == '\t')) k += 1;
    if (k == line.len) return null;
    const char = line[k];
    if (char != '`' and char != '~') return null;
    var len: usize = 0;
    while (k + len < line.len and line[k + len] == char) len += 1;
    if (len < 3) return null;
    const nl = std.mem.findScalarPos(u8, line, k, '\n') orelse line.len;
    const info = line[k + len .. nl];
    return .{
        .char = char,
        .len = len,
        .bare = std.mem.trim(u8, info, " \t\r").len == 0,
        .opens = char == '~' or std.mem.findScalar(u8, info, '`') == null,
    };
}

/// Where a code span opened by `run` backticks ends, after its closing
/// run of exactly as many; null when the paragraph ends first.
fn spanEnd(t: []const u8, from: usize, run: usize) ?usize {
    var j = from;
    while (j < t.len) {
        if (t[j] == '`') {
            var k: usize = 0;
            while (j + k < t.len and t[j + k] == '`') k += 1;
            if (k == run) return j + k;
            j += k;
            continue;
        }
        if (t[j] == '\n') {
            const next = std.mem.trimStart(u8, t[j + 1 ..], " \t\r");
            if (next.len == 0 or next[0] == '\n') return null;
        }
        j += 1;
    }
    return null;
}

fn isLoginChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '_';
}

/// `#` starts a reference: at the start, or after a character that
/// can't be part of a word, a path (`owner/repo#1`) or an entity (`&#1;`).
fn boundaryBefore(t: []const u8, i: usize) bool {
    if (i == 0) return true;
    const p = t[i - 1];
    if (std.ascii.isAlphanumeric(p)) return false;
    return std.mem.findScalar(u8, "/&_-.", p) == null;
}

/// Inside a URL: the word before it, up to a space, has `://`.
fn inUrl(t: []const u8, i: usize) bool {
    var s = i;
    while (s > 0) : (s -= 1) {
        const p = t[s - 1];
        if (std.ascii.isWhitespace(p) or p == '(' or p == '<') break;
    }
    return std.mem.find(u8, t[s..i], "://") != null;
}

const testing = std.testing;

fn testMap(_: ?*const anyopaque, arena: Allocator, n: u64) Allocator.Error!?Target {
    return switch (n) {
        12 => .{ .number = 7 },
        3 => .{ .text = try std.fmt.allocPrint(arena, "https://github.com/o/r/issues/{d}", .{n}) },
        else => null,
    };
}

test rewrite {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const map: Map = .{ .call = testMap };
    try testing.expectEqualStrings(
        "See #7, and (#7). Not #99, https://github.com/o/r/issues/3 too.",
        try rewrite(a, "See #12, and (#12). Not #99, #3 too.", map),
    );
    try testing.expectEqualStrings(
        "`#12` and o/r#12 and a#12 and &#12; and #12a and https://x.org/#12\n" ++
            "```\n#12\n```\n#7",
        try rewrite(a, "`#12` and o/r#12 and a#12 and &#12; and #12a and https://x.org/#12\n" ++
            "```\n#12\n```\n#12", map),
    );
    try testing.expectEqualStrings("# Heading 12", try rewrite(a, "# Heading 12", map));
    // A backtick without its closing run is text; a span ends with its
    // paragraph, and closes only on a run as long as its own.
    try testing.expectEqualStrings(
        "Type ` to quote. Fixed by #7.",
        try rewrite(a, "Type ` to quote. Fixed by #12.", map),
    );
    try testing.expectEqualStrings("`a\n\nb` #7", try rewrite(a, "`a\n\nb` #12", map));
    try testing.expectEqualStrings(
        "`` a ` #12 `` and ``#7``` #7",
        try rewrite(a, "`` a ` #12 `` and ``#12``` #12", map),
    );
    // A fence closes on its own kind, at least as long, with nothing after.
    try testing.expectEqualStrings(
        "```\n~~~\n#12\n```` x\n#12\n````\n#7\n~~~~\n#12\n~~~\n#12",
        try rewrite(a, "```\n~~~\n#12\n```` x\n#12\n````\n#12\n~~~~\n#12\n~~~\n#12", map),
    );
    // Not a fence: a span on one line.
    try testing.expectEqualStrings("```a``` #7", try rewrite(a, "```a``` #12", map));
    // A fence in a list item, indented 4 or by a tab, blank line and all.
    try testing.expectEqualStrings(
        "10. Run:\n\n    ```sh\n    a\n\n    b #12\n    ```\n\nSee #7",
        try rewrite(a, "10. Run:\n\n    ```sh\n    a\n\n    b #12\n    ```\n\nSee #12", map),
    );
    try testing.expectEqualStrings(
        "- a\n  - b\n\n\t```\n\tx\n\n\t#12\n\t```\n#7",
        try rewrite(a, "- a\n  - b\n\n\t```\n\tx\n\n\t#12\n\t```\n#12", map),
    );
}

fn testMentions(
    _: ?*const anyopaque,
    arena: Allocator,
    login: []const u8,
) Allocator.Error!?[]const u8 {
    if (std.mem.eql(u8, login, "ada")) return "@ada-l";
    if (std.mem.eql(u8, login, "dependabot[bot]")) return null;
    return try std.fmt.allocPrint(arena, "{s} (GitHub)", .{login});
}

test "mentions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings(
        "Thanks @ada-l and bob (GitHub), mail ada@x.org, `@ada`, @dependabot[bot]",
        try rewriteAll(a, "Thanks @ada and @bob, mail ada@x.org, `@ada`, @dependabot[bot]", null, .{
            .call = testMentions,
        }),
    );
}
