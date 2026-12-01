//! Files in the tree of a commit, for the small repositories the server
//! keeps its own data in: `registry.git`'s branch, a repository's
//! `refs/meta/public-policy`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const object = issuez.backend.object;
const Oid = object.Oid;
const Tree = object.Tree;

pub const Error = error{InvalidStore};

/// The files of `commit`'s tree.
pub fn filesAt(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    commit: Oid,
) (B.Error || Error)![]const Tree.Entry {
    const format = backend.objectFormat();
    const c_obj = try backend.readObject(arena, commit) orelse return error.InvalidStore;
    if (c_obj.kind != .commit) return error.InvalidStore;
    const c = object.Commit.parse(arena, format, c_obj.data) catch return error.InvalidStore;
    const t_obj = try backend.readObject(arena, c.tree) orelse return error.InvalidStore;
    if (t_obj.kind != .tree) return error.InvalidStore;
    return Tree.parse(arena, format, t_obj.data) catch error.InvalidStore;
}

/// The bytes of `name` among `files`; null when it isn't there.
pub fn read(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    files: []const Tree.Entry,
    name: []const u8,
) (B.Error || Error)!?[]const u8 {
    for (files) |f| if (std.mem.eql(u8, f.name, name)) {
        const obj = try backend.readObject(arena, f.oid) orelse return error.InvalidStore;
        if (obj.kind != .blob) return error.InvalidStore;
        return obj.data;
    };
    return null;
}

/// The bytes of `name` in the tree `ref` points at; null when the ref or
/// the file is missing.
pub fn readAtRef(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    ref: []const u8,
    name: []const u8,
) (B.Error || Error)!?[]const u8 {
    const tip = try backend.resolveRef(ref) orelse return null;
    return read(B, backend, arena, try filesAt(B, backend, arena, tip), name);
}
