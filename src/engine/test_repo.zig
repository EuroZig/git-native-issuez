//! What most engine tests start from: a repository on one simulated clone,
//! freed with its arena. Only tests import it; `root.zig` doesn't export it.
//!
//! ```
//! var fx: TestRepo = .{};
//! defer fx.deinit();
//! const arena, const sim, const repo = try fx.open(3);
//! ```

const std = @import("std");
const Allocator = std.mem.Allocator;
const GitSim = @import("../backend/GitSim.zig");
const object = @import("../backend/object.zig");
const Oid = object.Oid;
const repo_mod = @import("repo.zig");
const pins = @import("pins.zig");
const Repo = repo_mod.Repo(GitSim);

/// A commit of the code, not an issue's.
pub fn code(repo: Repo, arena: Allocator, parents: []const Oid, message: []const u8) !Oid {
    return repo.writeCommit(arena, parents, try repo.identity(arena, null), message);
}

/// A commit of the code with these files, at any depth.
pub fn codeWith(
    repo: Repo,
    arena: Allocator,
    parents: []const Oid,
    message: []const u8,
    files: []const [2][]const u8,
) !Oid {
    const who = try repo.identity(arena, null);
    const commit: object.Commit = .{
        .tree = try treeOf(repo.backend, arena, files, ""),
        .parents = parents,
        .author = who.author,
        .committer = who.committer,
        .message = message,
    };
    return repo.backend.writeObject(.commit, try commit.serializeAlloc(arena));
}

fn treeOf(sim: *GitSim, arena: Allocator, files: []const [2][]const u8, dir: []const u8) !Oid {
    var entries: std.ArrayList(object.Tree.Entry) = .empty;
    for (files) |f| {
        if (!std.mem.startsWith(u8, f[0], dir)) continue;
        const rest = f[0][dir.len..];
        const slash = std.mem.findScalar(u8, rest, '/');
        const name = rest[0 .. slash orelse rest.len];
        for (entries.items) |e| {
            if (std.mem.eql(u8, e.name, name)) break;
        } else try entries.append(arena, if (slash != null) .{
            .name = name,
            .oid = try treeOf(sim, arena, files, f[0][0 .. dir.len + name.len + 1]),
            .mode = object.Tree.Entry.dir_mode,
        } else .{ .name = name, .oid = try sim.writeObject(.blob, f[1]) });
    }
    return sim.writeObject(.tree, try object.Tree.serializeAlloc(arena, entries.items));
}

/// A patch as any tool may write one: its root with the revision `head`,
/// and the pin unless `pinned` is false.
pub fn rawPatch(
    repo: Repo,
    arena: Allocator,
    head: Oid,
    base: Oid,
    pinned: bool,
) !struct { id: []const u8, ref: []const u8, tip: Oid } {
    const text = "A patch\n\nState: open\nX-Kind: patch\nX-Base: main\nX-Revision: {s}\n" ++
        "X-Revision-Base: {s}\nFormat-Version: 1\n";
    const tip = try code(repo, arena, &.{}, try std.fmt.allocPrint(
        arena,
        text,
        .{ try head.hexAlloc(arena), try base.hexAlloc(arena) },
    ));
    var random: [16]u8 = undefined;
    repo.backend.randomBytes(&random);
    const id = @import("../format/uuid.zig").Uuid.fromRandom(random);
    const ref = try repo_mod.refNameOf(arena, id.slice());
    try repo.backend.updateRefs(&.{.{ .name = ref, .op = .{ .create = tip } }});
    if (pinned) try repo.backend.updateRefs(&.{
        (try pins.pinOf(arena, repo.backend, id.slice(), head)).?,
    });
    return .{ .id = ref[repo_mod.issue_ref_prefix.len..], .ref = ref, .tip = tip };
}

pub const TestRepo = struct {
    arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator),
    world: GitSim.World = undefined,
    sim: GitSim = undefined,
    repo: Repo = undefined,

    pub fn deinit(t: *TestRepo) void {
        t.arena_state.deinit();
    }

    pub fn open(t: *TestRepo, seed: u64) !struct { Allocator, *GitSim, Repo } {
        const arena = t.arena_state.allocator();
        t.world = .{ .seed = seed, .clones = &.{.{ .name = "a" }} };
        t.sim = try GitSim.init(arena, &t.world, 0);
        t.repo = .init(&t.sim);
        return .{ arena, &t.sim, t.repo };
    }

    /// A new issue and its ref name.
    pub fn issue(t: *TestRepo, spec: repo_mod.CreateSpec) !struct { repo_mod.Created, []const u8 } {
        const arena = t.arena_state.allocator();
        const created = try t.repo.create(arena, spec, .{});
        return .{ created, try repo_mod.refFor(arena, repo_mod.issue_ref_prefix, created.id) };
    }

    /// `message` as it is, in a commit on top of `ref`, which `Repo` might
    /// refuse to write.
    pub fn append(t: *TestRepo, ref: []const u8, message: []const u8) !Oid {
        const arena = t.arena_state.allocator();
        const tip = (try t.sim.resolveRef(ref)).?;
        const oid = try t.repo.writeCommit(arena, &.{tip}, try t.sim.identity(arena), message);
        try t.sim.updateRefs(&.{.{
            .name = ref,
            .op = .{ .update = .{ .new = oid, .old = tip } },
        }});
        return oid;
    }
};
