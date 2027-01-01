//! What two commits differ in, typed: files, hunks and lines. `parse`
//! reads git's own output (`GitProcess`), `ofFile` makes the hunks of two
//! texts for backends without a git (`GitSim`).

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("object.zig");
const Oid = object.Oid;

pub const Options = struct {
    /// Unchanged lines around a change.
    context: u32 = 3,
    /// False: only the files and how many lines changed in each.
    hunks: bool = true,
    /// Only these files, named from the top of the tree. A renamed file
    /// asked for by one of its names shows as added or deleted.
    paths: []const []const u8 = &.{},
};

pub const Diff = struct {
    /// Ordered by path as git does.
    files: []const File,
    /// The hunks were asked for, but are too many to hand out.
    too_long: bool = false,

    /// The file named `path` on either side, the new one first.
    pub fn find(d: Diff, path: []const u8) ?*const File {
        for (d.files) |*f| if (f.new) |s| if (std.mem.eql(u8, s.path, path)) return f;
        for (d.files) |*f| if (f.old) |s| if (std.mem.eql(u8, s.path, path)) return f;
        return null;
    }

    pub fn added(d: Diff) u64 {
        var n: u64 = 0;
        for (d.files) |f| n += f.added;
        return n;
    }

    pub fn deleted(d: Diff) u64 {
        var n: u64 = 0;
        for (d.files) |f| n += f.deleted;
        return n;
    }
};

pub const Status = enum { added, deleted, modified, renamed, copied, type_changed };

pub const File = struct {
    status: Status,
    /// Null when added.
    old: ?Side,
    /// Null when deleted.
    new: ?Side,
    /// Of a rename or copy, in percent.
    similarity: u8 = 0,
    /// git shows no lines of it: `hunks` is empty and nothing is counted.
    binary: bool = false,
    added: u32 = 0,
    deleted: u32 = 0,
    /// In order. A type change (a file that became a symlink) has the old
    /// one deleted and the new one added.
    hunks: []const Hunk = &.{},

    pub const Side = struct {
        path: []const u8,
        /// As in a tree: 0o100644, 0o100755, 0o120000 (a symlink), 0o160000
        /// (a submodule).
        mode: u32,
        oid: Oid,
    };

    /// The name it has now, or had.
    pub fn path(f: File) []const u8 {
        return (f.new orelse f.old.?).path;
    }
};

pub const Hunk = struct {
    /// From 1; the line before when the hunk has none on that side.
    old_start: u32,
    old_count: u32,
    new_start: u32,
    new_count: u32,
    /// What git found the hunk to be in: a function's line, often.
    section: []const u8 = "",
    lines: []const Line,
};

pub const Line = struct {
    kind: Kind,
    /// Without its LF; bytes as they are, of any encoding.
    text: []const u8,
    /// Its number in the old and the new file, 0 where it isn't.
    old: u32 = 0,
    new: u32 = 0,
    /// The file ends here without an LF.
    no_newline: bool = false,

    pub const Kind = enum {
        context,
        added,
        deleted,

        pub fn sign(k: Kind) u8 {
            return switch (k) {
                .context => ' ',
                .added => '+',
                .deleted => '-',
            };
        }
    };
};

/// The diff as `git diff` prints it: what `git apply` and people read.
pub fn write(d: Diff, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (d.files) |f| try writeFile(f, w);
}

pub fn writeFile(f: File, w: *std.Io.Writer) std.Io.Writer.Error!void {
    if (f.status != .type_changed) return writeSection(f, f.hunks, w);
    var gone = f;
    gone.status = .deleted;
    gone.new = null;
    var made = f;
    made.status = .added;
    made.old = null;
    const n: usize = if (f.hunks.len > 0 and f.hunks[0].new_count == 0) 1 else 0;
    try writeSection(gone, f.hunks[0..n], w);
    try writeSection(made, f.hunks[n..], w);
}

fn writeSection(f: File, hunks: []const Hunk, w: *std.Io.Writer) std.Io.Writer.Error!void {
    const old = f.old orelse f.new.?;
    const new = f.new orelse f.old.?;
    try w.print("diff --git {f} {f}\n", .{ quoted("a/", old.path), quoted("b/", new.path) });
    if (f.old == null) {
        try w.print("new file mode {o:0>6}\n", .{new.mode});
    } else if (f.new == null) {
        try w.print("deleted file mode {o:0>6}\n", .{old.mode});
    } else if (old.mode != new.mode) {
        try w.print("old mode {o:0>6}\nnew mode {o:0>6}\n", .{ old.mode, new.mode });
    }
    if (f.status == .renamed or f.status == .copied) {
        const verb = if (f.status == .renamed) "rename" else "copy";
        try w.print("similarity index {d}%\n{s} from {f}\n{s} to {f}\n", .{
            f.similarity, verb, quoted("", old.path), verb, quoted("", new.path),
        });
    }
    if (f.old == null or f.new == null or !old.oid.eql(new.oid)) {
        var none = new.oid;
        none.bytes = @splat(0);
        const from = (if (f.old) |s| s.oid else none).hex();
        const to = (if (f.new) |s| s.oid else none).hex();
        try w.print("index {s}..{s}", .{ from.short(), to.short() });
        if (f.old != null and f.new != null and old.mode == new.mode)
            try w.print(" {o:0>6}", .{new.mode});
        try w.writeByte('\n');
    }
    const a: Quoted = if (f.old == null) quoted("", "/dev/null") else quoted("a/", old.path);
    const b: Quoted = if (f.new == null) quoted("", "/dev/null") else quoted("b/", new.path);
    if (f.binary) return w.print("Binary files {f} and {f} differ\n", .{ a, b });
    if (hunks.len == 0) return;
    // A name with a space ends in a tab, for `patch`.
    const tab_a = if (std.mem.findScalar(u8, old.path, ' ') != null and f.old != null) "\t" else "";
    const tab_b = if (std.mem.findScalar(u8, new.path, ' ') != null and f.new != null) "\t" else "";
    try w.print("--- {f}{s}\n+++ {f}{s}\n", .{ a, tab_a, b, tab_b });
    for (hunks) |h| try writeHunk(h, w);
}

pub fn writeHunk(h: Hunk, w: *std.Io.Writer) std.Io.Writer.Error!void {
    try w.print("@@ -{d}", .{h.old_start});
    if (h.old_count != 1) try w.print(",{d}", .{h.old_count});
    try w.print(" +{d}", .{h.new_start});
    if (h.new_count != 1) try w.print(",{d}", .{h.new_count});
    try w.writeAll(" @@");
    if (h.section.len > 0) try w.print(" {s}", .{h.section});
    try w.writeByte('\n');
    for (h.lines) |l| {
        try w.writeByte(l.kind.sign());
        try w.writeAll(l.text);
        try w.writeAll(if (l.no_newline) "\n\\ No newline at end of file\n" else "\n");
    }
}

pub fn quoted(prefix: []const u8, path: []const u8) Quoted {
    return .{ .prefix = prefix, .path = path };
}

/// A path as git prints it with `core.quotePath` off.
pub const Quoted = struct {
    prefix: []const u8,
    path: []const u8,

    fn plain(path: []const u8) bool {
        for (path) |c| if (c < 0x20 or c == 0x7f or c == '"' or c == '\\') return false;
        return true;
    }

    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (plain(q.path)) return w.print("{s}{s}", .{ q.prefix, q.path });
        try w.print("\"{s}", .{q.prefix});
        for (q.path) |c| switch (c) {
            '"', '\\' => try w.print("\\{c}", .{c}),
            '\t' => try w.writeAll("\\t"),
            '\n' => try w.writeAll("\\n"),
            '\r' => try w.writeAll("\\r"),
            0x07 => try w.writeAll("\\a"),
            0x08 => try w.writeAll("\\b"),
            0x0b => try w.writeAll("\\v"),
            0x0c => try w.writeAll("\\f"),
            else => if (c < 0x20 or c == 0x7f)
                try w.print("\\{o:0>3}", .{c})
            else
                try w.writeByte(c),
        };
        try w.writeByte('"');
    }
};

pub const ParseError = error{ OutOfMemory, InvalidDiff };

/// Reads `git diff-tree -r -M -z --raw --numstat [-p] --no-abbrev <a> <b>`.
/// The result points into `out`.
pub fn parse(arena: Allocator, format: object.ObjectFormat, out: []const u8) ParseError!Diff {
    var files: std.ArrayList(File) = .empty;
    var rest = out;
    while (rest.len > 0 and rest[0] == ':') try files.append(arena, try parseRaw(format, &rest));
    for (files.items) |*f| try parseCounts(f, &rest);
    if (rest.len > 0) {
        // The separator, then the patches in the same order.
        if (rest[0] != 0) return error.InvalidDiff;
        rest = rest[1..];
        for (files.items) |*f| {
            var hunks: std.ArrayList(Hunk) = .empty;
            // A type change is a delete and a create.
            const sections: usize = if (f.status == .type_changed) 2 else 1;
            for (0..sections) |_| try parseSection(arena, &rest, &hunks);
            f.hunks = hunks.items;
        }
        if (rest.len > 0) return error.InvalidDiff;
    }
    return .{ .files = files.items };
}

fn field(rest: *[]const u8, end: u8) ParseError![]const u8 {
    const i = std.mem.findScalar(u8, rest.*, end) orelse return error.InvalidDiff;
    defer rest.* = rest.*[i + 1 ..];
    return rest.*[0..i];
}

/// `:<mode> <mode> <oid> <oid> <status>\0<path>\0[<path>\0]`
fn parseRaw(format: object.ObjectFormat, rest: *[]const u8) ParseError!File {
    rest.* = rest.*[1..];
    const old_mode = try parseMode(try field(rest, ' '));
    const new_mode = try parseMode(try field(rest, ' '));
    const old_oid = Oid.parseHex(format, try field(rest, ' ')) catch return error.InvalidDiff;
    const new_oid = Oid.parseHex(format, try field(rest, ' ')) catch return error.InvalidDiff;
    const letter = try field(rest, 0);
    const first = try field(rest, 0);
    if (letter.len == 0) return error.InvalidDiff;
    const status: Status = switch (letter[0]) {
        'A' => .added,
        'D' => .deleted,
        'M' => .modified,
        'R' => .renamed,
        'C' => .copied,
        'T' => .type_changed,
        else => return error.InvalidDiff,
    };
    const two = status == .renamed or status == .copied;
    const second = if (two) try field(rest, 0) else first;
    return .{
        .status = status,
        .old = if (status == .added)
            null
        else
            .{ .path = first, .mode = old_mode, .oid = old_oid },
        .new = if (status == .deleted)
            null
        else
            .{ .path = second, .mode = new_mode, .oid = new_oid },
        .similarity = if (letter.len > 1)
            std.fmt.parseInt(u8, letter[1..], 10) catch return error.InvalidDiff
        else
            0,
    };
}

fn parseMode(text: []const u8) ParseError!u32 {
    return std.fmt.parseInt(u32, text, 8) catch error.InvalidDiff;
}

/// `<added>\t<deleted>\t<path>\0`, a rename's path empty and both after it.
fn parseCounts(f: *File, rest: *[]const u8) ParseError!void {
    const added = try field(rest, '\t');
    const deleted = try field(rest, '\t');
    const path = try field(rest, 0);
    if (path.len == 0) for (0..2) |_| {
        _ = try field(rest, 0);
    };
    if (std.mem.eql(u8, added, "-")) {
        f.binary = true;
        return;
    }
    f.added = std.fmt.parseInt(u32, added, 10) catch return error.InvalidDiff;
    f.deleted = std.fmt.parseInt(u32, deleted, 10) catch return error.InvalidDiff;
}

const section_start = "diff --git ";

/// One file's headers and hunks. The paths there may be quoted; `--raw`
/// gave them.
fn parseSection(
    arena: Allocator,
    rest: *[]const u8,
    hunks: *std.ArrayList(Hunk),
) ParseError!void {
    if (!std.mem.startsWith(u8, rest.*, section_start)) return error.InvalidDiff;
    _ = try field(rest, '\n');
    while (rest.len > 0) {
        if (std.mem.startsWith(u8, rest.*, section_start)) return;
        const line = try field(rest, '\n');
        if (!std.mem.startsWith(u8, line, "@@ ")) continue;
        try hunks.append(arena, try parseHunk(arena, line, rest));
    }
}

/// `@@ -<start>[,<count>] +<start>[,<count>] @@[ <section>]`, and as many
/// lines as it says: what is in them can look like anything.
fn parseHunk(arena: Allocator, header: []const u8, rest: *[]const u8) ParseError!Hunk {
    var text = header["@@ ".len..];
    if (text.len == 0 or text[0] != '-') return error.InvalidDiff;
    text = text[1..];
    const old = try parseRange(try field(&text, ' '));
    if (text.len == 0 or text[0] != '+') return error.InvalidDiff;
    text = text[1..];
    const new = try parseRange(try field(&text, ' '));
    if (!std.mem.startsWith(u8, text, "@@")) return error.InvalidDiff;
    const section = std.mem.trimStart(u8, text[2..], " ");

    var lines: std.ArrayList(Line) = .empty;
    var old_line = old[0];
    var new_line = new[0];
    var old_left = old[1];
    var new_left = new[1];
    while (old_left > 0 or new_left > 0) {
        const raw = try field(rest, '\n');
        if (raw.len == 0) return error.InvalidDiff;
        const kind: Line.Kind = switch (raw[0]) {
            ' ' => .context,
            '+' => .added,
            '-' => .deleted,
            '\\' => {
                if (lines.items.len == 0) return error.InvalidDiff;
                lines.items[lines.items.len - 1].no_newline = true;
                continue;
            },
            else => return error.InvalidDiff,
        };
        const in_old = kind != .added;
        const in_new = kind != .deleted;
        if ((in_old and old_left == 0) or (in_new and new_left == 0)) return error.InvalidDiff;
        try lines.append(arena, .{
            .kind = kind,
            .text = raw[1..],
            .old = if (in_old) old_line else 0,
            .new = if (in_new) new_line else 0,
        });
        if (in_old) {
            old_line += 1;
            old_left -= 1;
        }
        if (in_new) {
            new_line += 1;
            new_left -= 1;
        }
    }
    if (rest.len > 0 and rest.*[0] == '\\') {
        _ = try field(rest, '\n');
        if (lines.items.len == 0) return error.InvalidDiff;
        lines.items[lines.items.len - 1].no_newline = true;
    }
    return .{
        .old_start = old[0],
        .old_count = old[1],
        .new_start = new[0],
        .new_count = new[1],
        .section = section,
        .lines = lines.items,
    };
}

/// Bounded, so that no sum of a start and a count overflows.
fn parseRange(text: []const u8) ParseError![2]u32 {
    const comma = std.mem.findScalar(u8, text, ',') orelse text.len;
    const start = std.fmt.parseInt(u31, text[0..comma], 10) catch return error.InvalidDiff;
    const count = if (comma == text.len)
        1
    else
        std.fmt.parseInt(u31, text[comma + 1 ..], 10) catch return error.InvalidDiff;
    return .{ start, count };
}

// ─── Without git ───────────────────────────────────────────────────────

/// As git decides it: a NUL in the first 8000 bytes.
pub fn isBinary(data: []const u8) bool {
    return std.mem.findScalar(u8, data[0..@min(data.len, 8000)], 0) != null;
}

/// The lines of `data`, without their LF; `ends` tells whether the last
/// one has it.
pub const Text = struct {
    lines: []const []const u8,
    ends: bool,

    pub fn split(arena: Allocator, data: []const u8) Allocator.Error!Text {
        var lines: std.ArrayList([]const u8) = .empty;
        const ends = data.len == 0 or data[data.len - 1] == '\n';
        const body = if (ends and data.len > 0) data[0 .. data.len - 1] else data;
        if (data.len > 0) {
            var it = std.mem.splitScalar(u8, body, '\n');
            while (it.next()) |line| try lines.append(arena, line);
        }
        return .{ .lines = lines.items, .ends = ends };
    }

    fn same(a: Text, i: usize, b: Text, j: usize) bool {
        const a_ends = a.ends or i + 1 < a.lines.len;
        const b_ends = b.ends or j + 1 < b.lines.len;
        return a_ends == b_ends and std.mem.eql(u8, a.lines[i], b.lines[j]);
    }
};

/// Beyond so many changed lines the middle of two texts is one change: the
/// search takes the square of them.
const max_changes = 1000;

/// `lines[i]` of the old text is `pairs[i]` of the new, or null: a longest
/// common subsequence (Myers), up to `max_changes`.
fn pairLines(arena: Allocator, a: Text, b: Text) Allocator.Error![]const ?u32 {
    const pairs = try arena.alloc(?u32, a.lines.len);
    @memset(pairs, null);
    var start: usize = 0;
    while (start < a.lines.len and start < b.lines.len and a.same(start, b, start)) : (start += 1)
        pairs[start] = @intCast(start);
    var a_end = a.lines.len;
    var b_end = b.lines.len;
    while (a_end > start and b_end > start and a.same(a_end - 1, b, b_end - 1)) {
        a_end -= 1;
        b_end -= 1;
        pairs[a_end] = @intCast(b_end);
    }
    const n: i32 = @intCast(a_end - start);
    const m: i32 = @intCast(b_end - start);
    if (n == 0 or m == 0) return pairs;

    const limit: i32 = @min(n + m, max_changes);
    const at = limit + 1;
    // The furthest old line on each diagonal, and that after each step.
    const v = try arena.alloc(i32, @intCast(2 * limit + 3));
    @memset(v, 0);
    var trace: std.ArrayList([]const i32) = .empty;
    var d: i32 = 0;
    const found = while (d <= limit) : (d += 1) {
        const lo: usize = @intCast(at - d - 1);
        const hi: usize = @intCast(at + d + 2);
        try trace.append(arena, try arena.dupe(i32, v[lo..hi]));
        var k: i32 = -d;
        while (k <= d) : (k += 2) {
            const i: usize = @intCast(at + k);
            var x = if (k == -d or (k != d and v[i - 1] < v[i + 1])) v[i + 1] else v[i - 1] + 1;
            while (x < n and x - k < m and
                a.same(start + @as(usize, @intCast(x)), b, start + @as(usize, @intCast(x - k))))
                x += 1;
            v[i] = x;
            if (x >= n and x - k >= m) break;
        } else continue;
        break true;
    } else false;
    if (!found) return pairs;

    var x = n;
    var y = m;
    while (d >= 0) : (d -= 1) {
        const k = x - y;
        const row = trace.items[@intCast(d)];
        const before = struct {
            /// `v[at + diagonal]` as step `step` found it.
            fn get(r: []const i32, step: i32, diagonal: i32) i32 {
                return r[@intCast(diagonal + step + 1)];
            }
        }.get;
        const down = k == -d or (k != d and before(row, d, k - 1) < before(row, d, k + 1));
        const prev_k = if (down) k + 1 else k - 1;
        const prev_x = if (d == 0) 0 else before(row, d, prev_k);
        const prev_y = if (d == 0) 0 else prev_x - prev_k;
        while (x > prev_x and y > prev_y) {
            x -= 1;
            y -= 1;
            pairs[start + @as(usize, @intCast(x))] =
                @intCast(start + @as(usize, @intCast(y)));
        }
        x = prev_x;
        y = prev_y;
    }
    return pairs;
}

/// The hunks that make `old` into `new`, neither of them binary.
pub fn ofFile(
    arena: Allocator,
    old: []const u8,
    new: []const u8,
    context: u32,
) Allocator.Error![]const Hunk {
    const a = try Text.split(arena, old);
    const b = try Text.split(arena, new);
    const pairs = try pairLines(arena, a, b);

    // Every line of both, deleted before added.
    var all: std.ArrayList(Line) = .empty;
    var j: usize = 0;
    for (0..a.lines.len + 1) |i| {
        const upto: usize = if (i == a.lines.len) b.lines.len else pairs[i] orelse j;
        if (i < a.lines.len and pairs[i] == null) {
            try all.append(arena, lineOf(.deleted, a, i, 0));
            continue;
        }
        while (j < upto) : (j += 1) try all.append(arena, lineOf(.added, b, 0, j));
        if (i == a.lines.len) break;
        var line = lineOf(.context, a, i, j);
        line.new = @intCast(j + 1);
        try all.append(arena, line);
        j += 1;
    }

    var hunks: std.ArrayList(Hunk) = .empty;
    var at: usize = 0;
    var old_line: u32 = 0; // before `at`
    var new_line: u32 = 0;
    while (true) {
        const first = for (all.items[at..], at..) |l, i| {
            if (l.kind != .context) break i;
        } else break;
        // Up to a run of context longer than two hunks share.
        var last = first;
        for (all.items[first..], first..) |l, i| {
            if (l.kind != .context) last = i;
            if (i - last > 2 * @as(usize, context)) break;
        }
        const from = @max(at, first -| context);
        const to = @min(all.items.len, last + 1 + context);
        for (all.items[at..from]) |_| {
            old_line += 1;
            new_line += 1;
        }
        var h: Hunk = .{
            .old_start = old_line,
            .old_count = 0,
            .new_start = new_line,
            .new_count = 0,
            .lines = all.items[from..to],
        };
        for (h.lines) |l| {
            if (l.kind != .added) h.old_count += 1;
            if (l.kind != .deleted) h.new_count += 1;
        }
        old_line += h.old_count;
        new_line += h.new_count;
        if (h.old_count > 0) h.old_start += 1;
        if (h.new_count > 0) h.new_start += 1;
        try hunks.append(arena, h);
        at = to;
    }
    return hunks.items;
}

fn lineOf(kind: Line.Kind, t: Text, i: usize, j: usize) Line {
    const n = if (kind == .added) j else i;
    return .{
        .kind = kind,
        .text = t.lines[n],
        .old = if (kind == .added) 0 else @intCast(i + 1),
        .new = if (kind == .added) @intCast(j + 1) else 0,
        .no_newline = !t.ends and n + 1 == t.lines.len,
    };
}

// ─── Comparing two versions of a branch ────────────────────────────────

/// The commits `head` has and `base` doesn't.
pub const Range = struct { base: Oid, head: Oid };

/// How the commits of one range became those of another (`git
/// range-diff`), in the order of the new one.
pub const RangeDiff = struct {
    pairs: []const Pair,

    pub const Pair = struct {
        change: Change,
        old: ?Commit,
        new: ?Commit,
        subject: []const u8,
        /// The diff of the two commits' patches, a line each: with `+`, `-`
        /// or a space for what changed between them, before the patch's own
        /// sign. Only of `changed`.
        diff: []const []const u8 = &.{},
    };

    pub const Change = enum { same, changed, added, deleted };

    pub const Commit = struct {
        /// From 1, the oldest.
        number: u32,
        oid: Oid,
    };
};

/// Reads `git -c core.abbrev=<full> range-diff --no-color`.
pub fn parseRangeDiff(
    arena: Allocator,
    format: object.ObjectFormat,
    out: []const u8,
) ParseError!RangeDiff {
    var pairs: std.ArrayList(RangeDiff.Pair) = .empty;
    var diff: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    while (lines.next()) |line| {
        if (line.len == 0 and pairs.items.len == 0) continue;
        const inner = "    ";
        if (std.mem.startsWith(u8, line, inner) and pairs.items.len > 0 and
            parsePair(format, line) == null)
        {
            try diff.append(arena, line[inner.len..]);
            pairs.items[pairs.items.len - 1].diff = diff.items;
            continue;
        }
        diff = .empty;
        try pairs.append(arena, parsePair(format, line) orelse return error.InvalidDiff);
    }
    return .{ .pairs = pairs.items };
}

/// `<n>:  <oid> <sign> <n>:  <oid> <subject>`, dashes for a side that is
/// missing, the numbers padded to one width.
fn parsePair(format: object.ObjectFormat, line: []const u8) ?RangeDiff.Pair {
    var rest = line;
    const old = parseMember(format, &rest) orelse return null;
    if (rest.len < 3 or rest[0] != ' ' or rest[2] != ' ') return null;
    const change: RangeDiff.Change = switch (rest[1]) {
        '=' => .same,
        '!' => .changed,
        '>' => .added,
        '<' => .deleted,
        else => return null,
    };
    rest = rest[3..];
    const new = parseMember(format, &rest) orelse return null;
    if ((old.commit == null) != (change == .added)) return null;
    if ((new.commit == null) != (change == .deleted)) return null;
    return .{
        .change = change,
        .old = old.commit,
        .new = new.commit,
        .subject = if (rest.len > 0) rest[1..] else "",
    };
}

fn parseMember(
    format: object.ObjectFormat,
    rest: *[]const u8,
) ?struct { commit: ?RangeDiff.Commit } {
    const text = std.mem.trimStart(u8, rest.*, " ");
    const colon = std.mem.findScalar(u8, text, ':') orelse return null;
    const id = std.mem.trimStart(u8, text[colon + 1 ..], " ");
    if (std.mem.eql(u8, text[0..colon], "-")) {
        const dashes = std.mem.findNone(u8, id, "-") orelse id.len;
        if (dashes == 0) return null;
        rest.* = id[dashes..];
        return .{ .commit = null };
    }
    const number = std.fmt.parseInt(u32, text[0..colon], 10) catch return null;
    const len = format.hexLen();
    if (id.len < len) return null;
    const oid = Oid.parseHex(format, id[0..len]) catch return null;
    rest.* = id[len..];
    return .{ .commit = .{ .number = number, .oid = oid } };
}

// ─── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;

test "parse: every kind of file, names and lines that look like headers" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const x = "1111111111111111111111111111111111111111";
    const y = "2222222222222222222222222222222222222222";
    const z = "0000000000000000000000000000000000000000";
    const out = ":100644 100644 " ++ x ++ " " ++ y ++ " M\x00bin\x00" ++
        ":000000 100644 " ++ z ++ " " ++ y ++ " A\x00empty\x00" ++
        ":100644 100755 " ++ x ++ " " ++ y ++ " M\x00t\tab\"q\x00" ++
        ":120000 100644 " ++ x ++ " " ++ y ++ " T\x00link\x00" ++
        ":100644 100644 " ++ x ++ " " ++ x ++ " R087\x00old\x00new\x00" ++
        "-\t-\tbin\x00" ++ "0\t0\tempty\x00" ++ "2\t2\tt\tab\"q\x00" ++ "1\t1\tlink\x00" ++
        "0\t0\t\x00old\x00new\x00" ++ "\x00" ++
        "diff --git a/bin b/bin\nindex 1..2 100644\nBinary files a/bin and b/bin differ\n" ++
        "diff --git a/empty b/empty\nnew file mode 100644\nindex 0..2\n" ++
        "diff --git \"a/t\\tab\\\"q\" \"b/t\\tab\\\"q\"\nold mode 100644\nnew mode 100755\n" ++
        "--- x\n+++ y\n@@ -1,2 +1,2 @@ fn main() void {\n-diff --git a b\n" ++
        "+@@ -1 +1 @@\n--- c\n\\ No newline at end of file\n+++ d\n" ++
        "diff --git a/link b/link\ndeleted file mode 120000\n--- a/link\n+++ /dev/null\n" ++
        "@@ -1 +0,0 @@\n-f\n\\ No newline at end of file\n" ++
        "diff --git a/link b/link\nnew file mode 100644\n--- /dev/null\n+++ b/link\n" ++
        "@@ -0,0 +1 @@\n+file\n" ++
        "diff --git a/old b/new\nsimilarity index 87%\nrename from old\nrename to new\n";
    const d = try parse(arena_state.allocator(), .sha1, out);
    try testing.expectEqual(@as(usize, 5), d.files.len);
    try testing.expect(d.files[0].binary and d.files[0].hunks.len == 0);
    try testing.expect(d.files[1].old == null and d.files[1].hunks.len == 0);
    const odd = d.find("t\tab\"q").?;
    try testing.expectEqual(@as(u32, 0o100755), odd.new.?.mode);
    const h = odd.hunks[0];
    try testing.expectEqualStrings("fn main() void {", h.section);
    try testing.expectEqualStrings("diff --git a b", h.lines[0].text);
    try testing.expectEqualStrings("-- c", h.lines[2].text);
    try testing.expect(h.lines[2].no_newline and !h.lines[3].no_newline);
    try testing.expectEqual(@as(u32, 2), h.lines[3].new);
    try testing.expectEqual(@as(usize, 2), d.find("link").?.hunks.len);
    const moved = d.find("old").?;
    try testing.expectEqualStrings("new", moved.path());
    try testing.expectEqual(@as(u8, 87), moved.similarity);
    try testing.expectEqual(@as(u64, 3), d.added());

    // Cut anywhere, it fails or reads less, never crashes.
    for (0..out.len) |n| _ = parse(arena_state.allocator(), .sha1, out[0..n]) catch |e| switch (e) {
        error.InvalidDiff => {},
        error.OutOfMemory => return e,
    };
}

/// `hunks` applied to `old`, as `patch` would.
fn applied(arena: Allocator, old: []const u8, hunks: []const Hunk) ![]const u8 {
    const a = try Text.split(arena, old);
    var out: std.ArrayList(u8) = .empty;
    var next: usize = 0;
    var ended = true;
    for (hunks) |h| {
        const from = if (h.old_count > 0) h.old_start - 1 else h.old_start;
        while (next < from) : (next += 1) {
            try out.appendSlice(arena, a.lines[next]);
            try out.append(arena, '\n');
        }
        for (h.lines) |l| {
            if (l.kind != .added) {
                try testing.expectEqualStrings(a.lines[next], l.text);
                try testing.expectEqual(@as(u32, @intCast(next + 1)), l.old);
                next += 1;
            }
            if (l.kind == .deleted) continue;
            try testing.expectEqual(std.mem.count(u8, out.items, "\n") + 1, l.new);
            try out.appendSlice(arena, l.text);
            ended = !l.no_newline;
            if (ended) try out.append(arena, '\n');
        }
    }
    while (next < a.lines.len) : (next += 1) {
        try out.appendSlice(arena, a.lines[next]);
        if (next + 1 < a.lines.len or a.ends) try out.append(arena, '\n');
    }
    return out.items;
}

test "ofFile: its hunks applied to the old text give the new one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(@as(usize, 0), (try ofFile(arena, "a\nb\n", "a\nb\n", 3)).len);
    const one = try ofFile(arena, "a\nb\nc\nd\ne\nf\ng\nh\ni\n", "a\nB\nc\nd\ne\nf\ng\nH\ni\n", 2);
    try testing.expectEqual(@as(usize, 2), one.len);
    try testing.expectEqual(@as(u32, 1), one[0].old_start);
    try testing.expectEqual(@as(u32, 4), one[0].new_count);
    try testing.expectEqual(@as(u32, 6), one[1].old_start);
    // Any more context and they are one.
    try testing.expectEqual(@as(usize, 1), (try ofFile(arena, "a\nb\nc\n", "A\nb\nC\n", 1)).len);

    var prng: std.Random.DefaultPrng = .init(70);
    const rand = prng.random();
    for (0..400) |_| {
        _ = arena_state.reset(.retain_capacity);
        var texts: [2]std.ArrayList(u8) = .{ .empty, .empty };
        for (&texts) |*t| {
            for (0..rand.uintLessThan(usize, 24)) |_|
                try t.appendSlice(arena, &.{ 'a' + rand.uintLessThan(u8, 4), '\n' });
            if (t.items.len > 0 and rand.boolean()) t.items.len -= 1;
        }
        const old, const new = .{ texts[0].items, texts[1].items };
        const hunks = try ofFile(arena, old, new, rand.uintLessThan(u32, 4));
        try testing.expectEqualStrings(new, try applied(arena, old, hunks));
    }
}

test "ofFile: texts with nothing in common, too long to compare, are one change" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var old: std.ArrayList(u8) = .empty;
    var new: std.ArrayList(u8) = .empty;
    for (0..3000) |i| {
        try old.print(arena, "old {d}\n", .{i});
        try new.print(arena, "new {d}\n", .{i});
    }
    const hunks = try ofFile(arena, old.items, new.items, 3);
    try testing.expectEqual(@as(usize, 1), hunks.len);
    try testing.expectEqual(@as(u32, 3000), hunks[0].old_count);
}

test parseRangeDiff {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const x = "1111111111111111111111111111111111111111";
    const dash = "----------------------------------------";
    const out = " 1:  " ++ x ++ " =  1:  " ++ x ++ " Same\n" ++
        " 2:  " ++ x ++ " !  3:  " ++ x ++ " Changed: 1\n" ++
        "    @@ f: x\n     +a\n    ++b\n" ++
        " 3:  " ++ x ++ " <  -:  " ++ dash ++ " Gone\n" ++
        " -:  " ++ dash ++ " >  2:  " ++ x ++ " New\n";
    const r = try parseRangeDiff(arena_state.allocator(), .sha1, out);
    try testing.expectEqual(@as(usize, 4), r.pairs.len);
    try testing.expectEqual(RangeDiff.Change.changed, r.pairs[1].change);
    try testing.expectEqualStrings("Changed: 1", r.pairs[1].subject);
    try testing.expectEqual(@as(u32, 3), r.pairs[1].new.?.number);
    try testing.expectEqual(@as(usize, 3), r.pairs[1].diff.len);
    try testing.expectEqualStrings("++b", r.pairs[1].diff[2]);
    try testing.expect(r.pairs[2].new == null and r.pairs[3].old == null);
    try testing.expectEqual(@as(usize, 0), (try parseRangeDiff(
        arena_state.allocator(),
        .sha1,
        "",
    )).pairs.len);
    try testing.expectError(
        error.InvalidDiff,
        parseRangeDiff(arena_state.allocator(), .sha1, "nonsense\n"),
    );
}
