//! Where the server keeps its files: one data directory, the container's
//! volume.
//!
//!     <data>/repos/<name>.git   the served repositories (bare)
//!     <data>/registry.git       the registry and the registry policy
//!     <data>/ssh/               sshd's host keys
//!     <data>/registry.lock      the registry lock, shared by all repositories
//!     <data>/hooks/pre-receive  a link to issuez-host, for core.hooksPath
//!     <data>/hooks/post-receive the same, to number new issues
//!
//! The data directory is `$ISSUEZ_HOST_DATA`, else `/data`.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const default_root = "/data";
pub const env_root = "ISSUEZ_HOST_DATA";

pub const repos_dir = "repos";
pub const registry_repo = "registry.git";
pub const host_keys_dir = "ssh";
pub const registry_lock = "registry.lock";
pub const hooks_dir = "hooks";

/// The longest repository name, `.git` included.
pub const max_repo_name = 100;

pub const Layout = struct {
    root: []const u8,

    pub fn fromEnviron(environ_map: *const std.process.Environ.Map) Layout {
        const root = environ_map.get(env_root) orelse default_root;
        return .{ .root = if (root.len == 0) default_root else root };
    }

    pub fn repos(l: Layout, arena: Allocator) Allocator.Error![]const u8 {
        return std.fs.path.join(arena, &.{ l.root, repos_dir });
    }

    pub fn registry(l: Layout, arena: Allocator) Allocator.Error![]const u8 {
        return std.fs.path.join(arena, &.{ l.root, registry_repo });
    }

    pub fn registryLock(l: Layout, arena: Allocator) Allocator.Error![]const u8 {
        return std.fs.path.join(arena, &.{ l.root, registry_lock });
    }

    pub fn hooks(l: Layout, arena: Allocator) Allocator.Error![]const u8 {
        return std.fs.path.join(arena, &.{ l.root, hooks_dir });
    }

    pub fn hostKeys(l: Layout, arena: Allocator) Allocator.Error![]const u8 {
        return std.fs.path.join(arena, &.{ l.root, host_keys_dir });
    }

    /// The path of a served repository. Null when the name isn't valid,
    /// so a name can never reach outside `repos/`.
    pub fn repo(l: Layout, arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
        if (!validRepoName(name)) return null;
        return try std.fs.path.join(arena, &.{ l.root, repos_dir, name });
    }
};

/// A repository name as people type it: `.git` is optional, so `project`
/// names `project.git`.
pub fn fullRepoName(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.endsWith(u8, name, ".git")) return name;
    return std.fmt.allocPrint(arena, "{s}.git", .{name});
}

/// `a-z`, `0-9`, `.`, `_` and `-` only, ending in `.git` with something
/// before it, and no leading `.`.
pub fn validRepoName(name: []const u8) bool {
    if (name.len > max_repo_name) return false;
    if (!std.mem.endsWith(u8, name, ".git") or name.len == ".git".len) return false;
    if (name[0] == '.') return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

test validRepoName {
    const t = std.testing;
    try t.expect(validRepoName("project.git"));
    try t.expect(validRepoName("my-project_2.0.git"));
    try t.expect(validRepoName("a.git"));
    try t.expect(!validRepoName(".git"));
    try t.expect(!validRepoName(".hidden.git"));
    try t.expect(!validRepoName("project"));
    try t.expect(!validRepoName("Project.git"));
    try t.expect(!validRepoName("../x.git"));
    try t.expect(!validRepoName("a/b.git"));
    try t.expect(!validRepoName("a b.git"));
    try t.expect(!validRepoName(""));
    var long: [max_repo_name + 1]u8 = @splat('x');
    @memcpy(long[long.len - 4 ..], ".git");
    try t.expect(!validRepoName(&long));
    try t.expect(validRepoName(long[1..]));
}

test fullRepoName {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try t.expectEqualStrings("project.git", try fullRepoName(arena, "project"));
    try t.expectEqualStrings("project.git", try fullRepoName(arena, "project.git"));
    // Still checked afterwards.
    try t.expect(!validRepoName(try fullRepoName(arena, "../x")));
}

test Layout {
    const t = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    try t.expectEqualStrings("/data", Layout.fromEnviron(&env).root);
    try env.put(env_root, "");
    try t.expectEqualStrings("/data", Layout.fromEnviron(&env).root);
    try env.put(env_root, "/srv/issues");
    const l = Layout.fromEnviron(&env);
    try t.expectEqualStrings("/srv/issues/repos", try l.repos(arena));
    try t.expectEqualStrings("/srv/issues/registry.git", try l.registry(arena));
    try t.expectEqualStrings("/srv/issues/ssh", try l.hostKeys(arena));
    try t.expectEqualStrings("/srv/issues/registry.lock", try l.registryLock(arena));
    try t.expectEqualStrings("/srv/issues/repos/p.git", (try l.repo(arena, "p.git")).?);
    try t.expectEqual(null, try l.repo(arena, "../registry.git"));
}
