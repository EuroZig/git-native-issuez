//! `#12` and `gh#12` in bodies and comments, from one numbering to
//! another. Issue numbers differ between forges (pull requests use numbers
//! too), so a mirror rewrites them: on pull a forge's `#12` becomes
//! `<alias>#12`, its number named by its source; on push `gh#12`, and a
//! bare `#12` of the default source, become the forge's number. A
//! reference to an issue the other side doesn't have becomes a full URL,
//! so it never points at the wrong one. Code spans, fenced code blocks and
//! URLs are left alone, as are `owner/repo#12`, `@gh#12` and `&#12;`.

const std = @import("std");
const Allocator = std.mem.Allocator;

/// What `#n` or `gh#n` becomes: a number there (`#7`), or a text (a URL,
/// `gh#12`); null leaves it.
pub const Target = union(enum) { number: u64, text: []const u8 };

pub const Map = struct {
    context: ?*const anyopaque = null,
    /// `label` is the word before the `#` (`gh` of `gh#12`): a source's
    /// alias or name, or anything else; "" for a bare `#12`.
    call: *const fn (
        context: ?*const anyopaque,
        arena: Allocator,
        label: []const u8,
        n: u64,
    ) Allocator.Error!?Target,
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
    var fenced = false;
    var line_start = true;
    while (i < t.len) {
        const c = t[i];
        if (line_start) {
            const rest = std.mem.trimStart(u8, t[i..], " ");
            if (std.mem.startsWith(u8, rest, "```") or std.mem.startsWith(u8, rest, "~~~")) {
                fenced = !fenced;
                // The fence line itself, as it is.
                const nl = std.mem.findScalarPos(u8, t, i, '\n') orelse t.len;
                const end = @min(t.len, nl + 1);
                try out.appendSlice(arena, t[i..end]);
                i = end;
                line_start = true;
                continue;
            }
        }
        line_start = c == '\n';
        if (fenced) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        if (c == '`') {
            // A code span: up to the same run of backticks.
            var run: usize = 0;
            while (i + run < t.len and t[i + run] == '`') run += 1;
            const fence = t[i .. i + run];
            const close = std.mem.findPos(u8, t, i + run, fence) orelse {
                try out.appendSlice(arena, t[i..]);
                return out.items;
            };
            try out.appendSlice(arena, t[i .. close + run]);
            i = close + run;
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
        const label = if (hashes and c == '#') labelBefore(t, i) else null;
        if (label != null and i + 1 < t.len and std.ascii.isDigit(t[i + 1])) {
            var end = i + 1;
            while (end < t.len and std.ascii.isDigit(t[end])) end += 1;
            const after_ok = end == t.len or !(std.ascii.isAlphanumeric(t[end]) or t[end] == '_');
            const start = i - label.?.len;
            if (after_ok and !inUrl(t, start)) {
                const n = std.fmt.parseInt(u64, t[i + 1 .. end], 10) catch 0;
                if (n > 0) if (try numbers.?.call(numbers.?.context, arena, label.?, n)) |target| {
                    // The label went out as it is: it is part of the reference.
                    out.items.len -= label.?.len;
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

/// The label of a reference whose `#` is at `i`: "" for a bare `#12`, the
/// word before it for `gh#12` (a letter, then letters, digits and `-`,
/// itself at a boundary); null when the `#` starts none.
fn labelBefore(t: []const u8, i: usize) ?[]const u8 {
    if (boundaryBefore(t, i)) return "";
    var k = i;
    while (k > 0 and (std.ascii.isAlphanumeric(t[k - 1]) or t[k - 1] == '-')) k -= 1;
    if (k == i or !std.ascii.isAlphabetic(t[k])) return null;
    if (k > 0 and t[k - 1] == '@') return null;
    if (!boundaryBefore(t, k)) return null;
    return t[k..i];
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

fn testMap(
    _: ?*const anyopaque,
    arena: Allocator,
    label: []const u8,
    n: u64,
) Allocator.Error!?Target {
    if (std.mem.eql(u8, label, "gh")) return .{ .number = n + 100 };
    if (label.len > 0) return null;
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
    // A label names the source: only one the map knows.
    try testing.expectEqualStrings(
        "#112, (#112), cb#12, x/gh#12, @gh#12, 9gh#12, `gh#12`, #7",
        try rewrite(a, "gh#12, (gh#12), cb#12, x/gh#12, @gh#12, 9gh#12, `gh#12`, #12", map),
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
