//! The code a patch is about (format.md §12): files at a commit, and where
//! the lines a comment is on are in another revision or the work tree.

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("../backend/contract.zig");
const object = @import("../backend/object.zig");
const diff = @import("../backend/diff.zig");
const review_fmt = @import("../format/review.zig");
const issue_model = @import("../model/issue.zig");
const patch_model = @import("../model/patch.zig");

const Oid = object.Oid;
const Lines = review_fmt.Lines;
const Anchor = patch_model.Anchor;

/// A file in a commit's tree.
pub const File = struct {
    /// As in `diff.File.Side`.
    mode: u32,
    oid: Oid,
    data: []const u8,
};

/// Which files a comment is to be shown in.
pub const Target = union(enum) {
    /// A revision and what it is compared with, null when that isn't known.
    revision: struct { head: Oid, base: ?Oid },
    /// The files as they are on disk; `HEAD`'s in a bare clone.
    work_tree,
};

/// Where a comment is in a `Target`.
pub const Place = union(enum) {
    at: struct {
        /// Another one than the comment's when the file was renamed.
        path: []const u8,
        side: review_fmt.Side,
        /// Null: on the file.
        lines: ?Lines,
    },
    /// Its lines changed or went: it is shown in its own revision.
    outdated,
};

/// A thread of a patch and where it is in a `Target`; null when it is on
/// no file.
pub const PlacedThread = struct { thread: patch_model.Thread, place: ?Place };

/// Reads the code through a backend, each file once. Everything lives in
/// `arena`.
pub fn Code(comptime B: type) type {
    return struct {
        const Self = @This();

        backend: *B,
        arena: Allocator,
        texts: std.StringHashMapUnmanaged(?[]const []const u8) = .empty,
        /// Where files went, by the two commits compared.
        moves: std.StringHashMapUnmanaged(diff.Diff) = .empty,

        pub const Error = B.Error || error{CorruptCode};

        pub fn init(arena: Allocator, backend: *B) Self {
            return .{ .backend = backend, .arena = arena };
        }

        /// The file `path` of `commit`, whatever its mode; null when there
        /// is none, or the commit isn't here.
        pub fn file(self: Self, commit: Oid, path: []const u8) Error!?File {
            const arena = self.arena;
            const o = (try self.backend.readObject(arena, commit)) orelse return null;
            if (o.kind != .commit) return null;
            const format = self.backend.objectFormat();
            const c = object.Commit.parse(arena, format, o.data) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidCommit => return error.CorruptCode,
            };
            var tree = c.tree;
            var parts = std.mem.splitScalar(u8, path, '/');
            while (parts.next()) |name| {
                const t = (try self.backend.readObject(arena, tree)) orelse return null;
                const entries = object.Tree.parse(arena, format, t.data) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.InvalidTree => return error.CorruptCode,
                };
                const entry = for (entries) |e| {
                    if (std.mem.eql(u8, e.name, name)) break e;
                } else return null;
                if (entry.isDir()) {
                    tree = entry.oid;
                    continue;
                }
                if (parts.next() != null) return null;
                const data = (try self.backend.readObject(arena, entry.oid)) orelse return null;
                return .{ .mode = entry.mode, .oid = entry.oid, .data = data.data };
            }
            return null;
        }

        /// The lines of a file, without their LF; null when it isn't there
        /// or is binary. `commit` null: the work tree's.
        pub fn lines(self: *Self, commit: ?Oid, path: []const u8) Error!?[]const []const u8 {
            const arena = self.arena;
            const key = if (commit) |c|
                try std.fmt.allocPrint(arena, "{f}:{s}", .{ c, path })
            else
                try std.fmt.allocPrint(arena, ":{s}", .{path});
            const entry = try self.texts.getOrPut(arena, key);
            if (entry.found_existing) return entry.value_ptr.*;
            entry.value_ptr.* = null;
            const data = if (commit) |c|
                ((try self.file(c, path)) orelse return null).data
            else
                (try self.workFile(path)) orelse return null;
            if (diff.isBinary(data)) return null;
            entry.value_ptr.* = (try diff.Text.split(arena, data)).lines;
            return entry.value_ptr.*;
        }

        fn workFile(self: Self, path: []const u8) Error!?[]const u8 {
            if (!@hasDecl(B, "repoFile")) return null;
            return self.backend.repoFile(self.arena, path) catch |e| {
                if (e == error.OutOfMemory) return error.OutOfMemory;
                // Too long to read, a directory, no leave to: no place.
                if (std.mem.eql(u8, @errorName(e), "Canceled")) return e;
                return null;
            };
        }

        pub const AnchorError = Error || error{
            /// The revision (on the old side, its base) has no such file,
            /// or it is binary and lines of it were named.
            NoSuchFile,
            /// The file is shorter.
            NoSuchLines,
        };

        /// An anchor for a comment on `where` of a revision with this
        /// `base`: checked, with its hash.
        pub fn anchor(
            self: *Self,
            revision: Oid,
            base: ?Oid,
            where: struct {
                path: []const u8,
                side: review_fmt.Side = .new,
                lines: ?Lines = null,
            },
        ) AnchorError!Anchor {
            const commit = switch (where.side) {
                .new => revision,
                .old => base orelse return error.NoSuchFile,
            };
            var out: Anchor = .{
                .revision = revision,
                .path = where.path,
                .side = where.side,
                .lines = where.lines,
            };
            const range = where.lines orelse {
                if (try self.file(commit, where.path) == null) return error.NoSuchFile;
                return out;
            };
            const all = (try self.lines(commit, where.path)) orelse return error.NoSuchFile;
            if (range.last > all.len) return error.NoSuchLines;
            out.hash = review_fmt.anchorOf(all[range.first - 1 .. range.last]);
            return out;
        }

        /// Where the comment `a` is in `target`. `own_base` is the base of
        /// the revision it was made on.
        pub fn place(self: *Self, a: Anchor, own_base: ?Oid, target: Target) Error!Place {
            const to: ?Oid = switch (target) {
                .revision => |r| blk: {
                    if (r.head.eql(a.revision)) return .{ .at = .{
                        .path = a.path,
                        .side = a.side,
                        .lines = a.lines,
                    } };
                    break :blk switch (a.side) {
                        .new => r.head,
                        .old => r.base orelse return .outdated,
                    };
                },
                // It has no old side.
                .work_tree => if (a.side == .new) null else return .outdated,
            };
            const from = switch (a.side) {
                .new => a.revision,
                .old => own_base,
            };
            var path = a.path;
            if (!try self.exists(to, path)) {
                path = (try self.movedTo(from orelse return .outdated, to, path)) orelse
                    return .outdated;
            }
            const range = a.lines orelse return .{ .at = .{
                .path = path,
                .side = a.side,
                .lines = null,
            } };
            const hash = a.hash orelse return .outdated;
            const all = (try self.lines(to, path)) orelse return .outdated;
            const now = review_fmt.relocate(all, range, hash) orelse return .outdated;
            return .{ .at = .{ .path = path, .side = a.side, .lines = now } };
        }

        /// `place` for a comment of patch `p`.
        pub fn placeOf(
            self: *Self,
            p: *const patch_model.Patch,
            a: Anchor,
            target: Target,
        ) Error!Place {
            const base = if (p.revision(a.revision)) |r| r.base else null;
            return self.place(a, base, target);
        }

        /// The patch's threads, as `patch.threads` has them, with their
        /// place in `target`. With `path` those on that file there, and the
        /// outdated ones that were on it.
        pub fn threads(
            self: *Self,
            issue: *const issue_model.Issue,
            target: Target,
            path: ?[]const u8,
        ) Error![]const PlacedThread {
            const p = &(issue.patch orelse return &.{});
            var out: std.ArrayList(PlacedThread) = .empty;
            for (try patch_model.threads(self.arena, issue)) |t| {
                const a = issue.comments[t.root].anchor;
                const at = if (a) |x| try self.placeOf(p, x, target) else null;
                if (path) |wanted| {
                    const on = switch (at orelse continue) {
                        .at => |x| x.path,
                        .outdated => a.?.path,
                    };
                    if (!std.mem.eql(u8, on, wanted)) continue;
                }
                try out.append(self.arena, .{ .thread = t, .place = at });
            }
            return out.items;
        }

        fn exists(self: *Self, commit: ?Oid, path: []const u8) Error!bool {
            const c = commit orelse return try self.workFile(path) != null;
            return try self.file(c, path) != null;
        }

        /// The new name of a file renamed between two commits. Not in the
        /// work tree, which isn't compared with anything.
        fn movedTo(self: *Self, from: Oid, to: ?Oid, path: []const u8) Error!?[]const u8 {
            if (!contract.hasCode(B)) return null;
            const target = to orelse return null;
            const key = try std.fmt.allocPrint(self.arena, "{f}..{f}", .{ from, target });
            const entry = try self.moves.getOrPut(self.arena, key);
            if (!entry.found_existing) {
                entry.value_ptr.* = .{ .files = &.{} };
                // Without the older commit there is nothing to compare.
                if (try self.backend.readObject(self.arena, from) != null and
                    try self.backend.readObject(self.arena, target) != null)
                    entry.value_ptr.* = try self.backend.diffCommits(
                        self.arena,
                        from,
                        target,
                        .{ .hunks = false },
                    );
            }
            for (entry.value_ptr.files) |f| {
                if (f.status != .renamed) continue;
                if (std.mem.eql(u8, f.old.?.path, path)) return f.new.?.path;
            }
            return null;
        }
    };
}

// ─── Tests ─────────────────────────────────────────────────────────────

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const T = @import("test_repo.zig");

test "Code: files, anchors and where they are in another revision" {
    var fx: T.TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(90);
    const base = try T.codeWith(repo, arena, &.{}, "base\n", &.{
        .{ "src/a.zig", "one\ntwo\nthree\n" }, .{ "bin", "\x00" },
    });
    const head = try T.codeWith(repo, arena, &.{base}, "head\n", &.{
        .{ "src/a.zig", "one\nTWO\nthree\n" }, .{ "bin", "\x00" },
    });
    // Two lines more before it, then the file renamed, then the line gone.
    const newer = try T.codeWith(repo, arena, &.{head}, "newer\n", &.{
        .{ "src/a.zig", "zero\nhalf\none\nTWO\nthree\n" },
    });
    const renamed = try T.codeWith(repo, arena, &.{head}, "renamed\n", &.{
        .{ "src/b.zig", "one\nTWO\nthree\n" },
    });
    const gone = try T.codeWith(repo, arena, &.{head}, "gone\n", &.{
        .{ "src/a.zig", "one\nthree\n" },
    });
    var code: Code(GitSim) = .init(arena, sim);
    try testing.expectEqualStrings("one\ntwo\nthree\n", (try code.file(base, "src/a.zig")).?.data);
    for ([_][]const u8{ "src", "src/a.zig/x", "a.zig", "src/c" }) |path|
        try testing.expect(try code.file(base, path) == null);

    const two: Lines = .{ .first = 2, .last = 2 };
    const a = try code.anchor(head, base, .{ .path = "src/a.zig", .lines = two });
    const old = try code.anchor(head, base, .{ .path = "src/a.zig", .side = .old, .lines = two });
    try testing.expect(!std.mem.eql(u8, a.hash.?.slice(), old.hash.?.slice()));
    const whole = try code.anchor(head, base, .{ .path = "bin" });
    try testing.expect(whole.hash == null);
    const far: Lines = .{ .first = 3, .last = 4 };
    try testing.expectError(
        error.NoSuchLines,
        code.anchor(head, base, .{ .path = "src/a.zig", .lines = far }),
    );
    for ([_][]const u8{ "bin", "nope" }) |path| try testing.expectError(
        error.NoSuchFile,
        code.anchor(head, base, .{ .path = path, .lines = two }),
    );

    const own = try code.place(a, base, .{ .revision = .{ .head = head, .base = null } });
    try testing.expectEqual(two, own.at.lines.?);
    const moved = try code.place(a, base, .{ .revision = .{ .head = newer, .base = base } });
    try testing.expectEqual(Lines{ .first = 4, .last = 4 }, moved.at.lines.?);
    const there = try code.place(a, base, .{ .revision = .{ .head = renamed, .base = base } });
    try testing.expectEqualStrings("src/b.zig", there.at.path);
    try testing.expectEqual(two, there.at.lines.?);
    const lost = try code.place(a, base, .{ .revision = .{ .head = gone, .base = base } });
    try testing.expect(lost == .outdated);
    // The old side is the target's base.
    const under = try code.place(old, base, .{ .revision = .{ .head = gone, .base = base } });
    try testing.expectEqual(two, under.at.lines.?);
    const baseless = try code.place(old, base, .{ .revision = .{ .head = gone, .base = null } });
    try testing.expect(baseless == .outdated);
    try testing.expect(try code.place(whole, base, .{
        .revision = .{ .head = gone, .base = base },
    }) == .outdated);

    // The work tree, with other line endings.
    try testing.expect(try code.place(a, base, .work_tree) == .outdated);
    _ = try sim.writeRepoFile(arena, "src/a.zig", "TWO\r\n");
    var fresh: Code(GitSim) = .init(arena, sim);
    const on_disk = try fresh.place(a, base, .work_tree);
    try testing.expectEqual(Lines{ .first = 1, .last = 1 }, on_disk.at.lines.?);
    try testing.expect(try fresh.place(old, base, .work_tree) == .outdated);
}
