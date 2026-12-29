//! git's config file syntax, for `.gitissuez` (as `.gitmodules` uses it):
//! `[section]` and `[section "subsection"]` headers, `key = value` lines,
//! `#` and `;` comments, double quotes, `\` escapes and continuations. A
//! key without `=` is `true`. Section and key names are case-insensitive
//! (lowercased here); subsections keep their case.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Entry = struct {
    /// Lowercased.
    section: []const u8,
    subsection: ?[]const u8 = null,
    /// Lowercased.
    key: []const u8,
    value: []const u8,
    line: u32,
};

pub const Problem = struct { line: u32, message: []const u8 };

pub const Parsed = struct {
    entries: []const Entry,
    /// Lines that don't parse; they are skipped, never fatal.
    problems: []const Problem,
};

pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!Parsed {
    var entries: std.ArrayList(Entry) = .empty;
    var problems: std.ArrayList(Problem) = .empty;
    var section: ?[]const u8 = null;
    var subsection: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var number: u32 = 0;
    while (lines.next()) |raw_line| {
        number += 1;
        var line = std.mem.trim(u8, raw_line, " \t\r");
        // A comment ends at its line, even after a backslash, as in git.
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        // Continuations: a value line ending in an unquoted backslash.
        var joined: std.ArrayList(u8) = .empty;
        const start = number;
        const value_line = line[0] != '[';
        while (value_line and line.len > 0 and line[line.len - 1] == '\\' and
            !escapedBackslash(line))
        {
            try joined.appendSlice(arena, line[0 .. line.len - 1]);
            line = std.mem.trim(u8, lines.next() orelse "", " \t\r");
            number += 1;
        }
        if (joined.items.len > 0) {
            try joined.appendSlice(arena, line);
            line = joined.items;
        }
        if (line.len == 0) continue;
        if (line[0] == '[') {
            const close = std.mem.findScalarLast(u8, line, ']') orelse {
                try problems.append(arena, .{ .line = start, .message = "a section without ]" });
                section = null;
                continue;
            };
            const head = std.mem.trim(u8, line[1..close], " \t");
            if (std.mem.findScalar(u8, head, '"')) |q| {
                const name = std.mem.trim(u8, head[0..q], " \t");
                const rest = head[q..];
                if (rest.len < 2 or rest[rest.len - 1] != '"') {
                    try problems.append(arena, .{ .line = start, .message = "a bad subsection" });
                    section = null;
                    continue;
                }
                section = try lower(arena, name);
                subsection = try unescape(arena, rest[1 .. rest.len - 1]);
            } else if (std.mem.findScalar(u8, head, '.')) |dot| {
                // The old `[section.sub]` form.
                section = try lower(arena, head[0..dot]);
                subsection = try lower(arena, head[dot + 1 ..]);
            } else {
                section = try lower(arena, head);
                subsection = null;
            }
            if (!validName(section.?)) {
                try problems.append(arena, .{ .line = start, .message = "a bad section name" });
                section = null;
            }
            continue;
        }
        const sec = section orelse {
            try problems.append(arena, .{ .line = start, .message = "a value outside a section" });
            continue;
        };
        const eq = std.mem.findScalar(u8, line, '=');
        const key_text = std.mem.trim(u8, if (eq) |e| line[0..e] else line, " \t");
        if (!validName(key_text)) {
            try problems.append(arena, .{ .line = start, .message = "a bad key" });
            continue;
        }
        const value = if (eq) |e| value: {
            const v = std.mem.trim(u8, line[e + 1 ..], " \t");
            break :value valueOf(arena, v) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unterminated => {
                    const msg = "an unterminated quote";
                    try problems.append(arena, .{ .line = start, .message = msg });
                    continue;
                },
            };
        } else "true";
        try entries.append(arena, .{
            .section = sec,
            .subsection = subsection,
            .key = try lower(arena, key_text),
            .value = value,
            .line = start,
        });
    }
    return .{ .entries = entries.items, .problems = problems.items };
}

fn escapedBackslash(line: []const u8) bool {
    var n: usize = 0;
    var i = line.len;
    while (i > 0 and line[i - 1] == '\\') : (i -= 1) n += 1;
    return n % 2 == 0;
}

fn validName(s: []const u8) bool {
    if (s.len == 0 or !std.ascii.isAlphabetic(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

fn lower(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const out = try arena.dupe(u8, s);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    return out;
}

/// A value: quotes join, `\n \t \\ \"` escape, an unquoted `#` or `;`
/// starts a comment, unquoted trailing space goes.
fn valueOf(arena: Allocator, s: []const u8) error{ OutOfMemory, Unterminated }![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var quoted = false;
    var kept: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '"') {
            quoted = !quoted;
            kept = out.items.len;
            continue;
        }
        if (!quoted and (c == '#' or c == ';')) break;
        if (c == '\\' and i + 1 < s.len) {
            i += 1;
            try out.append(arena, switch (s[i]) {
                'n' => '\n',
                't' => '\t',
                'b' => 8,
                else => s[i],
            });
            kept = out.items.len;
            continue;
        }
        try out.append(arena, c);
        if (quoted or (c != ' ' and c != '\t')) kept = out.items.len;
    }
    if (quoted) return error.Unterminated;
    return out.items[0..kept];
}

fn unescape(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) i += 1;
        try out.append(arena, s[i]);
    }
    return out.items;
}

/// The last value of `section[.subsection].key`; names lowercase.
pub fn get(
    entries: []const Entry,
    section: []const u8,
    subsection: ?[]const u8,
    key: []const u8,
) ?[]const u8 {
    var found: ?[]const u8 = null;
    for (entries) |e| {
        if (!std.mem.eql(u8, e.section, section) or !std.mem.eql(u8, e.key, key)) continue;
        if ((e.subsection == null) != (subsection == null)) continue;
        if (subsection) |s| if (!std.mem.eql(u8, e.subsection.?, s)) continue;
        found = e.value;
    }
    return found;
}

/// A change to a config file, for `edit`. Section and key names match
/// whatever their case; a subsection exactly.
pub const Edit = union(enum) {
    /// The key's one value: its first line changes, any others go; a key
    /// not there yet goes after its section's last key (a new section at
    /// the end of the file).
    set: KeyValue,
    /// One more value, after the key's others (a `[person]`'s logins).
    add: KeyValue,
    /// Every value of the key.
    unset: Key,
    /// The key's values equal to this one.
    unset_value: KeyValue,
    /// The section and all in it.
    remove_section: Section,

    pub const Section = struct { section: []const u8, subsection: ?[]const u8 = null };
    pub const Key = struct {
        section: []const u8,
        subsection: ?[]const u8 = null,
        key: []const u8,
    };
    pub const KeyValue = struct {
        section: []const u8,
        subsection: ?[]const u8 = null,
        key: []const u8,
        value: []const u8,
    };
};

pub const EditError = Allocator.Error || error{
    /// A section or key name git doesn't take.
    InvalidName,
    /// A value or subsection with a newline.
    InvalidValue,
};

/// `text` with `edits` applied in order, everything else as it was:
/// comments, order, spacing. A section left with no key goes (and the
/// blank line before it). Values are written as git would read them back:
/// quoted when they need it.
pub fn edit(arena: Allocator, text: []const u8, edits: []const Edit) EditError![]const u8 {
    var ls = try model(arena, text);
    for (edits) |e| switch (e) {
        .set => |kv| try setKey(arena, &ls, kv, true),
        .add => |kv| try setKey(arena, &ls, kv, false),
        .unset => |k| {
            removeKeys(&ls, k.section, k.subsection, k.key, null);
            dropEmpty(&ls, k.section, k.subsection);
        },
        .unset_value => |kv| {
            removeKeys(&ls, kv.section, kv.subsection, kv.key, kv.value);
            dropEmpty(&ls, kv.section, kv.subsection);
        },
        .remove_section => |sec| removeSection(&ls, sec.section, sec.subsection),
    };
    var out: std.ArrayList(u8) = .empty;
    for (ls.items) |l| {
        try out.appendSlice(arena, l.text);
        try out.append(arena, '\n');
    }
    return out.items;
}

const Line = struct {
    /// As in the file, without its newline (a continued value spans more).
    text: []const u8,
    kind: enum { header, key, other },
    /// Lowercased; null outside a section, or after a header that doesn't
    /// parse.
    section: ?[]const u8 = null,
    subsection: ?[]const u8 = null,
    /// A key line's: lowercased, and its value as read.
    key: []const u8 = "",
    value: []const u8 = "",
};

fn model(arena: Allocator, text: []const u8) Allocator.Error!std.ArrayList(Line) {
    var out: std.ArrayList(Line) = .empty;
    var section: ?[]const u8 = null;
    var subsection: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    var pieces: std.ArrayList([]const u8) = .empty;
    while (lines.next()) |l| try pieces.append(arena, l);
    // The newline ending the file ends its last line.
    if (pieces.items.len > 0 and pieces.items[pieces.items.len - 1].len == 0) _ = pieces.pop();
    var n: usize = 0;
    while (n < pieces.items.len) : (n += 1) {
        const first = n;
        var line = std.mem.trim(u8, pieces.items[n], " \t\r");
        var joined: std.ArrayList(u8) = .empty;
        while (line.len > 0 and line[line.len - 1] == '\\' and !escapedBackslash(line) and
            n + 1 < pieces.items.len)
        {
            try joined.appendSlice(arena, line[0 .. line.len - 1]);
            n += 1;
            line = std.mem.trim(u8, pieces.items[n], " \t\r");
        }
        if (joined.items.len > 0) {
            try joined.appendSlice(arena, line);
            line = joined.items;
        }
        const raw = try std.mem.join(arena, "\n", pieces.items[first .. n + 1]);
        if (line.len == 0 or line[0] == '#' or line[0] == ';') {
            try out.append(arena, .{ .text = raw, .kind = .other });
            continue;
        }
        if (line[0] == '[') {
            section, subsection = try header(arena, line);
            try out.append(arena, .{
                .text = raw,
                .kind = .header,
                .section = section,
                .subsection = subsection,
            });
            continue;
        }
        const sec = section orelse {
            try out.append(arena, .{ .text = raw, .kind = .other });
            continue;
        };
        const eq = std.mem.findScalar(u8, line, '=');
        const key_text = std.mem.trim(u8, if (eq) |e| line[0..e] else line, " \t");
        const value = if (eq) |e|
            valueOf(arena, std.mem.trim(u8, line[e + 1 ..], " \t")) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Unterminated => null,
            }
        else
            "true";
        if (!validName(key_text) or value == null) {
            try out.append(arena, .{ .text = raw, .kind = .other });
            continue;
        }
        try out.append(arena, .{
            .text = raw,
            .kind = .key,
            .section = sec,
            .subsection = subsection,
            .key = try lower(arena, key_text),
            .value = value.?,
        });
    }
    return out;
}

/// A header line's section and subsection; a null section when it
/// doesn't parse.
fn header(
    arena: Allocator,
    line: []const u8,
) Allocator.Error!struct { ?[]const u8, ?[]const u8 } {
    const close = std.mem.findScalarLast(u8, line, ']') orelse return .{ null, null };
    const head = std.mem.trim(u8, line[1..close], " \t");
    var name: []const u8 = head;
    var sub: ?[]const u8 = null;
    if (std.mem.findScalar(u8, head, '"')) |q| {
        const rest = head[q..];
        if (rest.len < 2 or rest[rest.len - 1] != '"') return .{ null, null };
        name = std.mem.trim(u8, head[0..q], " \t");
        sub = try unescape(arena, rest[1 .. rest.len - 1]);
    } else if (std.mem.findScalar(u8, head, '.')) |dot| {
        name = head[0..dot];
        sub = try lower(arena, head[dot + 1 ..]);
    }
    if (!validName(name)) return .{ null, null };
    return .{ try lower(arena, name), sub };
}

fn inSection(l: Line, section: []const u8, subsection: ?[]const u8) bool {
    const s = l.section orelse return false;
    if (!std.ascii.eqlIgnoreCase(s, section)) return false;
    if ((l.subsection == null) != (subsection == null)) return false;
    if (subsection) |want| return std.mem.eql(u8, l.subsection.?, want);
    return true;
}

fn isKey(l: Line, section: []const u8, subsection: ?[]const u8, key: []const u8) bool {
    return l.kind == .key and inSection(l, section, subsection) and
        std.ascii.eqlIgnoreCase(l.key, key);
}

fn setKey(
    arena: Allocator,
    ls: *std.ArrayList(Line),
    kv: Edit.KeyValue,
    replace: bool,
) EditError!void {
    if (!validName(kv.section) or !validName(kv.key)) return error.InvalidName;
    if (std.mem.findScalar(u8, kv.value, '\n') != null) return error.InvalidValue;
    if (kv.subsection) |sub| if (std.mem.findAny(u8, sub, "\n\x00") != null)
        return error.InvalidValue;
    const new_line: Line = .{
        .text = "",
        .kind = .key,
        .section = try lower(arena, kv.section),
        .subsection = kv.subsection,
        .key = try lower(arena, kv.key),
        .value = kv.value,
    };
    // The key there already: its first line takes the value (`set`), or
    // the new one follows its last (`add`).
    var at: ?usize = null;
    var i: usize = 0;
    while (i < ls.items.len) {
        const l = ls.items[i];
        if (!isKey(l, kv.section, kv.subsection, kv.key)) {
            i += 1;
            continue;
        }
        if (replace and at != null) {
            _ = ls.orderedRemove(i);
            continue;
        }
        at = i;
        i += 1;
    }
    if (at) |n| {
        var l = new_line;
        l.text = try keyText(arena, indentOf(ls.items[n].text), kv.key, kv.value);
        if (replace) ls.items[n] = l else try ls.insert(arena, n + 1, l);
        return;
    }
    // The section's last block: after its last key, or its header.
    var head: ?usize = null;
    for (ls.items, 0..) |l, n| {
        if (l.kind == .header and inSection(l, kv.section, kv.subsection)) head = n;
    }
    if (head) |h| {
        var after = h;
        var indent: []const u8 = "\t";
        var n = h + 1;
        while (n < ls.items.len and ls.items[n].kind != .header) : (n += 1) {
            if (ls.items[n].kind == .key) {
                after = n;
                indent = indentOf(ls.items[n].text);
            }
        }
        var l = new_line;
        l.text = try keyText(arena, indent, kv.key, kv.value);
        try ls.insert(arena, after + 1, l);
        return;
    }
    // A new section, at the end, a blank line before it.
    const last_blank = ls.items.len > 0 and
        std.mem.trim(u8, ls.items[ls.items.len - 1].text, " \t\r").len == 0;
    if (ls.items.len > 0 and !last_blank) try ls.append(arena, .{ .text = "", .kind = .other });
    try ls.append(arena, .{
        .text = try headerText(arena, kv.section, kv.subsection),
        .kind = .header,
        .section = new_line.section,
        .subsection = kv.subsection,
    });
    var l = new_line;
    l.text = try keyText(arena, "\t", kv.key, kv.value);
    try ls.append(arena, l);
}

fn removeKeys(
    ls: *std.ArrayList(Line),
    section: []const u8,
    subsection: ?[]const u8,
    key: []const u8,
    value: ?[]const u8,
) void {
    var i: usize = 0;
    while (i < ls.items.len) {
        const l = ls.items[i];
        const match = isKey(l, section, subsection, key) and
            (value == null or std.mem.eql(u8, l.value, value.?));
        if (match) _ = ls.orderedRemove(i) else i += 1;
    }
}

/// A section with no key and nothing but blank lines goes.
fn dropEmpty(ls: *std.ArrayList(Line), section: []const u8, subsection: ?[]const u8) void {
    var n: usize = ls.items.len;
    while (n > 0) {
        n -= 1;
        const l = ls.items[n];
        if (l.kind != .header or !inSection(l, section, subsection)) continue;
        var end = n + 1;
        var empty = true;
        while (end < ls.items.len and ls.items[end].kind != .header) : (end += 1) {
            if (std.mem.trim(u8, ls.items[end].text, " \t\r").len > 0) empty = false;
        }
        if (empty) {
            removeBlock(ls, n, end);
            n = @min(n, ls.items.len);
        }
    }
}

fn removeSection(ls: *std.ArrayList(Line), section: []const u8, subsection: ?[]const u8) void {
    var n: usize = ls.items.len;
    while (n > 0) {
        n -= 1;
        const l = ls.items[n];
        if (l.kind != .header or !inSection(l, section, subsection)) continue;
        var end = n + 1;
        while (end < ls.items.len and ls.items[end].kind != .header) end += 1;
        removeBlock(ls, n, end);
        // The blank line before it may have gone too.
        n = @min(n, ls.items.len);
    }
}

/// Lines `start..end` go; a blank line left before the next section (or
/// at the end) by that goes too.
fn removeBlock(ls: *std.ArrayList(Line), start: usize, end: usize) void {
    var k = end;
    while (k > start) {
        k -= 1;
        _ = ls.orderedRemove(k);
    }
    const blank = struct {
        fn f(l: Line) bool {
            return l.kind == .other and std.mem.trim(u8, l.text, " \t\r").len == 0;
        }
    }.f;
    if (start > 0 and blank(ls.items[start - 1]) and
        (start == ls.items.len or blank(ls.items[start]) or ls.items[start].kind == .header))
    {
        // Keep one blank line between two sections.
        if (start == ls.items.len or blank(ls.items[start])) _ = ls.orderedRemove(start - 1);
    }
}

fn indentOf(line: []const u8) []const u8 {
    var n: usize = 0;
    while (n < line.len and (line[n] == ' ' or line[n] == '\t')) n += 1;
    return line[0..n];
}

/// `[section "subsection"]`, the subsection escaped as git reads it.
pub fn headerText(
    arena: Allocator,
    section: []const u8,
    subsection: ?[]const u8,
) Allocator.Error![]const u8 {
    const sub = subsection orelse return std.fmt.allocPrint(arena, "[{s}]", .{section});
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "[{s} \"", .{section});
    for (sub) |c| {
        if (c == '"' or c == '\\') try out.append(arena, '\\');
        try out.append(arena, c);
    }
    try out.appendSlice(arena, "\"]");
    return out.items;
}

/// `key = value`, quoted when git would otherwise read it differently.
pub fn keyText(
    arena: Allocator,
    indent: []const u8,
    key: []const u8,
    value: []const u8,
) Allocator.Error![]const u8 {
    if (value.len == 0) return std.fmt.allocPrint(arena, "{s}{s} =", .{ indent, key });
    const edge = value[0] == ' ' or value[0] == '\t' or value[value.len - 1] == ' ' or
        value[value.len - 1] == '\t';
    const quote = edge or std.mem.findAny(u8, value, "#;\"\\") != null;
    if (!quote) return std.fmt.allocPrint(arena, "{s}{s} = {s}", .{ indent, key, value });
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s}{s} = \"", .{ indent, key });
    for (value) |c| switch (c) {
        '"' => try out.appendSlice(arena, "\\\""),
        '\\' => try out.appendSlice(arena, "\\\\"),
        '\t' => try out.appendSlice(arena, "\\t"),
        else => try out.append(arena, c),
    };
    try out.append(arena, '"');
    return out.items;
}

const testing = std.testing;

test parse {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a,
        \\# The repository's own config
        \\[mirror "GitHub"]
        \\    url = github:acme/app   ; trailing comment
        \\    Primary
        \\[Person "ada"]
        \\    name = "Ada  Lovelace"
        \\    note = one \
        \\two
        \\    esc = "a\"b\\c"
        \\oops
        \\[issue]
        \\    workflowStates = backlog,ready
        \\[bad section
        \\x = 1
    );
    try testing.expectEqualStrings("github:acme/app", get(p.entries, "mirror", "GitHub", "url").?);
    try testing.expectEqualStrings("true", get(p.entries, "mirror", "GitHub", "primary").?);
    try testing.expectEqualStrings("Ada  Lovelace", get(p.entries, "person", "ada", "name").?);
    try testing.expectEqualStrings("one two", get(p.entries, "person", "ada", "note").?);
    try testing.expectEqualStrings("a\"b\\c", get(p.entries, "person", "ada", "esc").?);
    const states = get(p.entries, "issue", null, "workflowstates").?;
    try testing.expectEqualStrings("backlog,ready", states);
    try testing.expect(get(p.entries, "issue", null, "x") == null);
    try testing.expectEqual(@as(usize, 2), p.problems.len);
}

test "parse: a comment ending in a backslash doesn't continue" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const p = try parse(a,
        \\# shared drive: C:\issues\
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
        \\; and this one \
        \\    primary = true
    );
    try testing.expectEqual(@as(usize, 0), p.problems.len);
    const url = get(p.entries, "mirror", "codeberg", "url").?;
    try testing.expectEqualStrings("forgejo:acme/app", url);
    try testing.expectEqualStrings("true", get(p.entries, "mirror", "codeberg", "primary").?);
}

test edit {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "# Mirrors of acme/app\n" ++
        "[mirrors]\n" ++
        "    primary = github ; the first\n" ++
        "\n" ++
        "[mirror \"github\"]\n" ++
        "    url = github:acme/app\n" ++
        "\n" ++
        "[Person \"ada\"]\n" ++
        "    github = ada\n" ++
        "    github = ada-old\n";
    // Set: the line changes in place; comments and spacing stay.
    const t1 = try edit(a, text, &.{
        .{ .set = .{ .section = "MIRRORS", .key = "primary", .value = "codeberg" } },
        .{ .set = .{ .section = "mirrors", .key = "maxWrites", .value = "100" } },
        .{ .set = .{
            .section = "mirror",
            .subsection = "codeberg",
            .key = "url",
            .value = "forgejo:acme/app",
        } },
    });
    try testing.expectEqualStrings("# Mirrors of acme/app\n" ++
        "[mirrors]\n" ++
        "    primary = codeberg\n" ++
        "    maxWrites = 100\n" ++
        "\n" ++
        "[mirror \"github\"]\n" ++
        "    url = github:acme/app\n" ++
        "\n" ++
        "[Person \"ada\"]\n" ++
        "    github = ada\n" ++
        "    github = ada-old\n" ++
        "\n" ++
        "[mirror \"codeberg\"]\n" ++
        "\turl = forgejo:acme/app\n", t1);
    // Logins: one more, one less; a section emptied goes, blank line too.
    const ada = "ada";
    const t2 = try edit(a, t1, &.{
        .{ .add = .{
            .section = "person",
            .subsection = ada,
            .key = "codeberg",
            .value = "ada-l",
        } },
        .{ .unset_value = .{
            .section = "person",
            .subsection = ada,
            .key = "github",
            .value = "ada-old",
        } },
        .{ .unset = .{ .section = "mirror", .subsection = "github", .key = "url" } },
        .{ .remove_section = .{ .section = "mirror", .subsection = "codeberg" } },
    });
    try testing.expectEqualStrings("# Mirrors of acme/app\n" ++
        "[mirrors]\n" ++
        "    primary = codeberg\n" ++
        "    maxWrites = 100\n" ++
        "\n" ++
        "[Person \"ada\"]\n" ++
        "    github = ada\n" ++
        "    codeberg = ada-l\n", t2);
    // Values come back as written, quoted where they must be.
    const odd = [_][]const u8{
        " lead", "a # b", "semi;colon", "q\"uote", "back\\slash", "tab\there", "",
    };
    const sub = "s \"q\"";
    for (odd) |v| {
        const e: Edit = .{ .set = .{ .section = "x", .subsection = sub, .key = "k", .value = v } };
        const t = try edit(a, "", &.{e});
        const p = try parse(a, t);
        try testing.expectEqual(@as(usize, 0), p.problems.len);
        try testing.expectEqualStrings(v, get(p.entries, "x", sub, "k").?);
    }
    const newline: Edit = .{ .set = .{ .section = "x", .key = "k", .value = "a\nb" } };
    try testing.expectError(error.InvalidValue, edit(a, "", &.{newline}));
    const spaced: Edit = .{ .set = .{ .section = "x", .key = "a b", .value = "1" } };
    try testing.expectError(error.InvalidName, edit(a, "", &.{spaced}));
    // Nothing to do: the same bytes, a missing final newline added.
    try testing.expectEqualStrings("[a]\n\tk = 1\n", try edit(a, "[a]\n\tk = 1", &.{}));
}
