//! What a clone that can't push sent through the forge, per issue:
//! `refs/issuez-sent/<remote>/<uuid>`, a blob, never pushed. It keeps
//! what the forge has from you as far as this clone knows, so nothing goes
//! twice while the hub hasn't mirrored it yet, and tells sync and the
//! front ends what is still waiting.
//!
//! ```
//! account ada
//! number 12
//! provider github:acme/app#12
//! title <fingerprint>
//! body <fingerprint>
//! state closed completed
//! comment <commit> <forge comment id> <fingerprint>
//! comment <commit> <forge comment id> deleted
//! react - +1
//! react <commit> heart
//! ```
//!
//! Lines this version doesn't know are skipped. Losing the ref costs at
//! most a write sent again (the forge then has the same value) or found
//! by its marker.

const std = @import("std");
const Allocator = std.mem.Allocator;
const state_mod = @import("state.zig");
const Oid = @import("../backend/object.zig").Oid;

pub const Fingerprint = state_mod.Fingerprint;
pub const fingerprint = state_mod.fingerprint;

pub const ref_prefix = "refs/issuez-sent/";

pub const Comment = struct {
    /// The comment's commit here, hex.
    oid: []const u8,
    /// Its ID on the forge.
    id: u64,
    /// The text sent, or null once deleted there.
    body: ?Fingerprint,
};

pub const Reaction = struct {
    /// The comment's commit, hex; null for the issue.
    target: ?[]const u8,
    emoji: []const u8,
};

pub const Record = struct {
    /// Who sent it: the forge account's login.
    account: ?[]const u8 = null,
    account_id: ?u64 = null,
    /// Destination of a create whose response may not have reached us.
    pending_repository: ?[]const u8 = null,
    /// The issue's number on the forge, once created there.
    number: ?u64 = null,
    /// Its `Provider-ID` there, once created there: the hub's import of it
    /// has this one.
    provider: ?[]const u8 = null,
    title: ?Fingerprint = null,
    body: ?Fingerprint = null,
    /// `open`, `closed` or `closed <reason>`.
    state: ?[]const u8 = null,
    comments: std.ArrayList(Comment) = .empty,
    /// The reactions you have there.
    reactions: std.ArrayList(Reaction) = .empty,

    pub fn comment(r: *const Record, oid: []const u8) ?*Comment {
        for (r.comments.items) |*c| if (std.mem.eql(u8, c.oid, oid)) return c;
        return null;
    }

    pub fn setComment(r: *Record, arena: Allocator, c: Comment) Allocator.Error!void {
        if (r.comment(c.oid)) |have| {
            have.* = c;
        } else try r.comments.append(arena, c);
    }

    pub fn hasReaction(r: *const Record, x: Reaction) bool {
        return containsReaction(r.reactions.items, x);
    }

    pub fn setReaction(r: *Record, arena: Allocator, x: Reaction, on: bool) Allocator.Error!void {
        var i: usize = 0;
        while (i < r.reactions.items.len) {
            if (sameReaction(x, r.reactions.items[i])) {
                _ = r.reactions.orderedRemove(i);
            } else i += 1;
        }
        if (on) try r.reactions.append(arena, x);
    }

    pub fn isEmpty(r: *const Record) bool {
        return r.pending_repository == null and r.number == null and r.provider == null and
            r.title == null and
            r.body == null and r.state == null and
            r.comments.items.len == 0 and r.reactions.items.len == 0;
    }

    pub fn serialize(r: *const Record, arena: Allocator) Allocator.Error![]const u8 {
        var aw: std.Io.Writer.Allocating = .init(arena);
        write(r, &aw.writer) catch return error.OutOfMemory;
        return aw.written();
    }

    fn write(r: *const Record, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (r.account) |a| try w.print("account {s}\n", .{a});
        if (r.account_id) |id| try w.print("account-id {d}\n", .{id});
        if (r.pending_repository) |p| try w.print("pending-repository {s}\n", .{p});
        if (r.number) |n| try w.print("number {d}\n", .{n});
        if (r.provider) |p| try w.print("provider {s}\n", .{p});
        if (r.title) |f| try w.print("title {s}\n", .{&f});
        if (r.body) |f| try w.print("body {s}\n", .{&f});
        if (r.state) |s| try w.print("state {s}\n", .{s});
        for (r.comments.items) |c| {
            try w.print("comment {s} {d} ", .{ c.oid, c.id });
            if (c.body) |f| try w.print("{s}\n", .{&f}) else try w.writeAll("deleted\n");
        }
        for (r.reactions.items) |x|
            try w.print("react {s} {s}\n", .{ x.target orelse "-", x.emoji });
    }

    pub fn parse(arena: Allocator, data: []const u8) Allocator.Error!Record {
        var r: Record = .{};
        var lines = std.mem.tokenizeScalar(u8, data, '\n');
        while (lines.next()) |line| {
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const key = words.next() orelse continue;
            const a = words.next() orelse continue;
            if (std.mem.eql(u8, key, "account")) {
                r.account = try arena.dupe(u8, a);
            } else if (std.mem.eql(u8, key, "account-id")) {
                r.account_id = std.fmt.parseInt(u64, a, 10) catch null;
            } else if (std.mem.eql(u8, key, "pending-repository")) {
                r.pending_repository = try arena.dupe(u8, a);
            } else if (std.mem.eql(u8, key, "provider")) {
                r.provider = try arena.dupe(u8, a);
            } else if (std.mem.eql(u8, key, "number")) {
                r.number = std.fmt.parseInt(u64, a, 10) catch null;
            } else if (std.mem.eql(u8, key, "title")) {
                r.title = fp(a);
            } else if (std.mem.eql(u8, key, "body")) {
                r.body = fp(a);
            } else if (std.mem.eql(u8, key, "state")) {
                r.state = try arena.dupe(u8, std.mem.trim(u8, line["state".len..], " "));
            } else if (std.mem.eql(u8, key, "comment")) {
                const id = std.fmt.parseInt(u64, words.next() orelse continue, 10) catch continue;
                const b = words.next() orelse continue;
                const body = if (std.mem.eql(u8, b, "deleted")) null else fp(b) orelse continue;
                try r.setComment(arena, .{ .oid = try arena.dupe(u8, a), .id = id, .body = body });
            } else if (std.mem.eql(u8, key, "react")) {
                const emoji = words.next() orelse continue;
                const target = if (std.mem.eql(u8, a, "-")) null else try arena.dupe(u8, a);
                try r.setReaction(arena, .{
                    .target = target,
                    .emoji = try arena.dupe(u8, emoji),
                }, true);
            }
        }
        return r;
    }
};

pub fn containsReaction(list: []const Reaction, x: Reaction) bool {
    for (list) |y| if (sameReaction(x, y)) return true;
    return false;
}

fn sameReaction(a: Reaction, b: Reaction) bool {
    if ((a.target == null) != (b.target == null)) return false;
    if (a.target) |t| if (!std.mem.eql(u8, t, b.target.?)) return false;
    return std.mem.eql(u8, a.emoji, b.emoji);
}

fn fp(s: []const u8) ?Fingerprint {
    if (s.len != @sizeOf(Fingerprint)) return null;
    for (s) |ch| if (!std.ascii.isHex(ch)) return null;
    return s[0..@sizeOf(Fingerprint)].*;
}

/// `refs/issuez-sent/<remote>/<uuid>`; an empty `id` gives the prefix.
pub fn refName(arena: Allocator, remote: []const u8, id: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, ref_prefix ++ "{s}/{s}", .{ remote, id });
}

/// The records of one remote, on a backend.
pub fn Store(comptime B: type) type {
    return struct {
        const Self = @This();
        pub const Error = B.Error || error{RefConflict};

        backend: *B,
        remote: []const u8,

        /// The record and the blob it was read from (for `save`'s check).
        pub const Loaded = struct { record: Record, blob: ?Oid };
        const Op = @import("../backend/contract.zig").RefUpdate.Op;

        pub fn load(self: Self, arena: Allocator, id: []const u8) B.Error!Loaded {
            const name = try refName(arena, self.remote, id);
            const none: Loaded = .{ .record = .{}, .blob = null };
            const tip = (try self.backend.resolveRef(name)) orelse return none;
            const obj = (try self.backend.readObject(arena, tip)) orelse
                return .{ .record = .{}, .blob = tip };
            if (obj.kind != .blob) return .{ .record = .{}, .blob = tip };
            return .{ .record = try Record.parse(arena, obj.data), .blob = tip };
        }

        pub fn save(self: Self, arena: Allocator, id: []const u8, l: *Loaded) Error!void {
            const name = try refName(arena, self.remote, id);
            if (l.record.isEmpty()) {
                if (l.blob) |old|
                    try self.backend.updateRefs(&.{.{ .name = name, .op = .{ .delete = old } }});
                l.blob = null;
                return;
            }
            const data = try l.record.serialize(arena);
            const oid = try self.backend.writeObject(.blob, data);
            if (l.blob) |old| {
                if (old.eql(oid)) return;
                const op: Op = .{ .update = .{ .new = oid, .old = old } };
                try self.backend.updateRefs(&.{.{ .name = name, .op = op }});
            } else try self.backend.updateRefs(&.{.{ .name = name, .op = .{ .create = oid } }});
            l.blob = oid;
        }

        /// The issues with a record.
        pub fn ids(self: Self, arena: Allocator) B.Error![]const []const u8 {
            const prefix = try refName(arena, self.remote, "");
            const entries = try self.backend.listRefs(arena, prefix);
            var out: std.ArrayList([]const u8) = .empty;
            for (entries) |e| try out.append(arena, e.name[prefix.len..]);
            return out.items;
        }
    };
}

const testing = std.testing;

test "a record goes round" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: Record = .{ .number = 12, .title = fingerprint("T"), .state = "closed completed" };
    try r.setComment(arena, .{ .oid = "ab12", .id = 7, .body = fingerprint("hi") });
    try r.setComment(arena, .{ .oid = "cd34", .id = 8, .body = null });
    try r.setReaction(arena, .{ .target = null, .emoji = "+1" }, true);
    try r.setReaction(arena, .{ .target = "ab12", .emoji = "heart" }, true);
    try r.setReaction(arena, .{ .target = null, .emoji = "+1" }, true);
    const text = try r.serialize(arena);
    const back = try Record.parse(arena, text);
    try testing.expectEqualStrings(text, try back.serialize(arena));
    try testing.expectEqual(@as(?u64, 12), back.number);
    try testing.expectEqual(@as(usize, 2), back.reactions.items.len);
    try testing.expect(back.comment("cd34").?.body == null);
    try testing.expect(back.hasReaction(.{ .target = "ab12", .emoji = "heart" }));
    // Unknown and broken lines are skipped.
    const odd = try Record.parse(arena, "future x y\ncomment zz\nnumber 3\n");
    try testing.expectEqual(@as(?u64, 3), odd.number);
}
