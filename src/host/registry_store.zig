//! `registry.git`: the registry (`registry`) and the registry policy
//! (`policy`), files on `refs/heads/main`. Every change is a commit on the
//! last one, and the branch moves only from the tip that was read, so a
//! write that raced another fails with RefConflict instead of losing it.
//!
//! The lock (`lock`) keeps a reader's decision and its write together:
//! hold it from before `load` until after `commit`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const object = issuez.backend.object;
const Oid = object.Oid;
const Tree = object.Tree;
const registry_mod = @import("registry.zig");
const tree_file = @import("tree_file.zig");
const GitProcess = issuez.backend.GitProcess;
const Registry = registry_mod.Registry;

pub const branch = "refs/heads/main";
pub const registry_file = "registry";
pub const policy_file = "policy";

pub const File = struct { name: []const u8, data: []const u8 };

pub fn Store(comptime B: type) type {
    return struct {
        backend: *B,

        const Self = @This();

        pub const Snapshot = struct {
            /// Null before the first commit.
            tip: ?Oid,
            /// The tip's files.
            files: []const Tree.Entry,
            registry: Registry,
        };

        pub const LoadError = B.Error || registry_mod.ParseError || error{InvalidStore};
        pub const CommitError = B.Error ||
            Allocator.Error ||
            error{ RefConflict, IdentityUnknown };

        pub fn init(backend: *B) Self {
            return .{ .backend = backend };
        }

        /// No branch yet: an empty registry. A branch without the file is
        /// InvalidStore.
        pub fn load(
            s: Self,
            arena: Allocator,
            diag: *registry_mod.Diagnostic,
        ) LoadError!Snapshot {
            const tip = try s.backend.resolveRef(branch) orelse
                return .{ .tip = null, .files = &.{}, .registry = .init(arena) };
            const files = try tree_file.filesAt(B, s.backend, arena, tip);
            // Without it the counter would start again and reuse numbers.
            const text = try tree_file.read(B, s.backend, arena, files, registry_file) orelse
                return error.InvalidStore;
            return .{
                .tip = tip,
                .files = files,
                .registry = try Registry.parse(arena, text, diag),
            };
        }

        /// A file of the snapshot (`policy_file`, say); null when absent.
        pub fn readFile(
            s: Self,
            arena: Allocator,
            snap: Snapshot,
            name: []const u8,
        ) (B.Error || error{InvalidStore})!?[]const u8 {
            return tree_file.read(B, s.backend, arena, snap.files, name);
        }

        /// The snapshot's registry, written as the next commit.
        pub fn saveRegistry(
            s: Self,
            arena: Allocator,
            snap: Snapshot,
            message: []const u8,
        ) CommitError!Oid {
            const text = try snap.registry.writeAlloc(arena);
            return s.commit(arena, snap, &.{.{ .name = registry_file, .data = text }}, message);
        }

        /// One commit on the snapshot's tip that adds or replaces `changes`
        /// and keeps the other files.
        pub fn commit(
            s: Self,
            arena: Allocator,
            snap: Snapshot,
            changes: []const File,
            message: []const u8,
        ) CommitError!Oid {
            return commitFiles(B, s.backend, arena, branch, snap.tip, snap.files, changes, message);
        }
    };
}

/// One commit at `ref` on `tip` (null: a new ref) whose tree is `files`
/// with `changes` added or replacing theirs. The ref moves only from
/// `tip`: RefConflict otherwise.
pub fn commitFiles(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    ref: []const u8,
    tip: ?Oid,
    files: []const Tree.Entry,
    changes: []const File,
    message: []const u8,
) (B.Error || Allocator.Error || error{ RefConflict, IdentityUnknown })!Oid {
    var entries: std.ArrayList(Tree.Entry) = .empty;
    for (files) |f| {
        for (changes) |c| {
            if (std.mem.eql(u8, c.name, f.name)) break;
        } else try entries.append(arena, f);
    }
    for (changes) |c| try entries.append(arena, .{
        .name = c.name,
        .oid = try backend.writeObject(.blob, c.data),
    });
    const tree = try backend.writeObject(.tree, try Tree.serializeAlloc(arena, entries.items));
    const who = try backend.identity(arena);
    const parents: []const Oid = if (tip) |p| &.{p} else &.{};
    const c: object.Commit = .{
        .tree = tree,
        .parents = try arena.dupe(Oid, parents),
        .author = who.author,
        .committer = who.committer,
        .message = try std.fmt.allocPrint(arena, "{s}\n", .{
            std.mem.trimEnd(u8, message, "\n"),
        }),
    };
    const new = try backend.writeObject(.commit, try c.serializeAlloc(arena));
    const op: issuez.backend.contract.RefUpdate.Op = if (tip) |old|
        .{ .update = .{ .new = new, .old = old } }
    else
        .{ .create = new };
    try backend.updateRefs(&.{.{ .name = ref, .op = op }});
    return new;
}

/// The server's own git environment: none of a push's `GIT_*` variables
/// (its GIT_DIR, its quarantine), and the server's commit identity.
pub fn serverEnviron(
    arena: Allocator,
    environ_map: *const std.process.Environ.Map,
) Allocator.Error!*std.process.Environ.Map {
    const env = try arena.create(std.process.Environ.Map);
    env.* = try environ_map.clone(arena);
    var git_vars: std.ArrayList([]const u8) = .empty;
    for (env.keys()) |k| if (std.mem.startsWith(u8, k, "GIT_"))
        try git_vars.append(arena, try arena.dupe(u8, k));
    for (git_vars.items) |k| _ = env.swapRemove(k);
    try env.put("GIT_AUTHOR_NAME", server_name);
    try env.put("GIT_AUTHOR_EMAIL", server_email);
    try env.put("GIT_COMMITTER_NAME", server_name);
    try env.put("GIT_COMMITTER_EMAIL", server_email);
    return env;
}

/// Who the server's own commits (registry, policies) are by.
pub const server_name = "issuez-host";
pub const server_email = "issuez-host@invalid";

/// What the shell and keys-command read of `registry.git`.
pub const Loaded = struct {
    registry: Registry,
    /// The registry policy's text; null without one.
    policy: ?[]const u8,
};

/// `registry.git` at `path`, read with git; null when there is no such
/// repository yet (a server before setup).
pub fn loadFromDisk(
    io: std.Io,
    gpa: Allocator,
    arena: Allocator,
    environ_map: *const std.process.Environ.Map,
    path: []const u8,
    diag: *registry_mod.Diagnostic,
) (GitProcess.Error || Store(GitProcess).LoadError)!?Loaded {
    const env = try serverEnviron(arena, environ_map);
    var git = GitProcess.open(io, gpa, .{ .path = path, .environ_map = env }) catch |e|
        switch (e) {
            error.NotARepository => return null,
            else => |other| return other,
        };
    defer git.close();
    const store = Store(GitProcess).init(&git);
    const snap = try store.load(arena, diag);
    return .{
        .registry = snap.registry,
        .policy = try store.readFile(arena, snap, policy_file),
    };
}

/// Waits for the registry lock, which every repository on the server
/// shares. Closing the file releases it, as does the process ending.
pub fn lock(io: std.Io, path: []const u8) std.Io.File.OpenError!std.Io.File {
    return std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .lock = .exclusive });
}

// ── Tests ────────────────────────────────────────────────────────────────

const t = std.testing;
const GitSim = issuez.backend.GitSim;

fn expectRoundTrip(comptime B: type, backend: *B, arena: Allocator) !void {
    const store: Store(B) = .init(backend);
    var diag: registry_mod.Diagnostic = .{};

    var snap = try store.load(arena, &diag);
    try t.expectEqual(null, snap.tip);
    try t.expectEqual(0, snap.registry.entries.items.len);

    // Setup's first commit: both files.
    _ = try snap.registry.createId("SHA256:aaaa", "admin@x.org");
    const first = try store.commit(arena, snap, &.{
        .{ .name = registry_file, .data = try snap.registry.writeAlloc(arena) },
        .{ .name = policy_file, .data = "admin mail:admin@x.org\n" },
    }, "Set up the registry");

    // A later change keeps the policy.
    snap = try store.load(arena, &diag);
    try t.expect(snap.tip.?.eql(first));
    _ = try snap.registry.createId("SHA256:bbbb", "b@x.org");
    const second = try store.saveRegistry(arena, snap, "New ID 2 for b@x.org");

    const now = try store.load(arena, &diag);
    try t.expect(now.tip.?.eql(second));
    try t.expect(now.registry.idOfKey("SHA256:bbbb").eql(.{ .number = 2 }));
    try t.expectEqual(3, now.registry.next);
    try t.expectEqualStrings(
        "admin mail:admin@x.org\n",
        (try store.readFile(arena, now, policy_file)).?,
    );
    try t.expectEqual(null, try store.readFile(arena, now, "missing"));

    // A write from a stale snapshot doesn't overwrite the newer one.
    try t.expectError(error.RefConflict, store.saveRegistry(arena, snap, "Late"));
    try t.expect((try backend.resolveRef(branch)).?.eql(second));
}

test "store on the simulator" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var world: GitSim.World = .{ .clones = &.{.{ .name = "registry" }} };
    var sim = try GitSim.init(arena, &world, 0);
    try expectRoundTrip(GitSim, &sim, arena);

    // A branch that lost the file doesn't read as a new, empty registry.
    var world2: GitSim.World = .{ .clones = &.{.{ .name = "registry" }} };
    var sim2 = try GitSim.init(arena, &world2, 0);
    const store: Store(GitSim) = .init(&sim2);
    var diag: registry_mod.Diagnostic = .{};
    const empty = try store.load(arena, &diag);
    _ = try store.commit(arena, empty, &.{.{ .name = policy_file, .data = "" }}, "Policy only");
    try t.expectError(error.InvalidStore, store.load(arena, &diag));
}

test "store on git, in a bare repository" {
    const gpa = t.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fmt.allocPrint(
        arena,
        ".zig-cache/tmp/{s}/registry.git",
        .{tmp.sub_path},
    );
    var env = try t.environ.createMap(arena);
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_AUTHOR_NAME", "issuez-host");
    try env.put("GIT_AUTHOR_EMAIL", "issuez-host@example.invalid");
    try env.put("GIT_COMMITTER_NAME", "issuez-host");
    try env.put("GIT_COMMITTER_EMAIL", "issuez-host@example.invalid");
    const init = try std.process.run(arena, t.io, .{
        .argv = &.{ "git", "init", "-q", "--bare", path },
        .environ_map = &env,
    });
    try t.expect(init.term == .exited and init.term.exited == 0);

    var git = try GitProcess.open(t.io, gpa, .{ .path = path, .environ_map = &env });
    defer git.close();
    try expectRoundTrip(GitProcess, &git, arena);

    // git itself reads what was written.
    const show = try std.process.run(arena, t.io, .{
        .argv = &.{ "git", "-C", path, "show", "main:registry" },
        .environ_map = &env,
    });
    try t.expectEqualStrings(
        \\# issuez-host registry: <id> <type>:<value> [primary]
        \\next 3
        \\1 ssh:SHA256:aaaa
        \\1 mail:admin@x.org primary
        \\2 ssh:SHA256:bbbb
        \\2 mail:b@x.org primary
        \\
    , show.stdout);
}

test lock {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/registry.lock", .{tmp.sub_path});
    const held = try lock(t.io, path);
    // A second open of the file can't take it while it is held.
    const other = try std.Io.Dir.cwd().openFile(t.io, path, .{});
    defer other.close(t.io);
    try t.expect(!try other.tryLock(t.io, .exclusive));
    held.close(t.io);
    try t.expect(try other.tryLock(t.io, .exclusive));
}
