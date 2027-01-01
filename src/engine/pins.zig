//! The refs a patch has besides its issue's (format.md §12): a pin for
//! every revision, `refs/patches/<uuid>/<oid>` on that commit, which keeps
//! the proposed commits and brings them to every clone, and the local
//! `refs/issuez-drafts/<uuid>`, a review not submitted yet.

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("../backend/contract.zig");
const object = @import("../backend/object.zig");
const uuid_fmt = @import("../format/uuid.zig");
const issue_model = @import("../model/issue.zig");

const Oid = object.Oid;
const Issue = issue_model.Issue;

pub const ref_prefix = "refs/patches/";
/// Local only, never pushed.
pub const draft_ref_prefix = "refs/issuez-drafts/";

/// What a pin's name says.
pub const Pin = struct {
    /// The patch's UUID.
    id: []const u8,
    revision: Oid,

    /// From `<uuid>/<oid>`, the name without `ref_prefix`; null when it is
    /// neither.
    pub fn parse(format: object.ObjectFormat, rest: []const u8) ?Pin {
        const slash = std.mem.findScalar(u8, rest, '/') orelse return null;
        if (!uuid_fmt.isCanonical(rest[0..slash])) return null;
        return .{
            .id = rest[0..slash],
            .revision = Oid.parseHex(format, rest[slash + 1 ..]) catch return null,
        };
    }
};

pub fn refName(arena: Allocator, id: []const u8, revision: Oid) Allocator.Error![]const u8 {
    const hex = revision.hex();
    return std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ ref_prefix, id, hex.slice() });
}

pub fn draftRefName(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}{s}", .{ draft_ref_prefix, id });
}

/// Whether `revision` is one of patch `issue`'s.
pub fn isRevision(issue: *const Issue, revision: Oid) bool {
    const p = &(issue.patch orelse return false);
    return p.revision(revision) != null;
}

/// The update that pins `revision`, for the transaction that records it.
/// None when it is pinned already: a pin never moves.
pub fn pinOf(
    arena: Allocator,
    backend: anytype,
    id: []const u8,
    revision: Oid,
) !?contract.RefUpdate {
    const name = try refName(arena, id, revision);
    if (try backend.resolveRef(name) != null) return null;
    return .{ .name = name, .op = .{ .create = revision } };
}

const testing = std.testing;

test Pin {
    const id = "0b6c4f63-6f5a-4a3e-9c2b-1d2e3f4a5b6c";
    const oid = "1111111111111111111111111111111111111111";
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const pin = Pin.parse(.sha1, id ++ "/" ++ oid).?;
    try testing.expectEqualStrings(id, pin.id);
    const name = try refName(arena_state.allocator(), pin.id, pin.revision);
    try testing.expectEqualStrings(ref_prefix ++ id ++ "/" ++ oid, name);
    for ([_][]const u8{
        "",
        id,
        id ++ "/",
        id ++ "/" ++ oid ++ "/x",
        id ++ "/" ++ oid[1..],
        "fix/" ++ oid,
        id ++ "/" ++ "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
    }) |bad| try testing.expect(Pin.parse(.sha1, bad) == null);
}
