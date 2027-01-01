//! GitProcess against real git, in temporary repositories. One cat-file
//! session has to serve many reads, and `GitSim` has to agree with git on
//! OIDs and merge bases.

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const GitProcess = issuez.backend.GitProcess;
const GitSim = issuez.backend.GitSim;
const object = issuez.backend.object;
const Oid = object.Oid;

const io = testing.io;

const Repo = struct {
    tmp: testing.TmpDir,
    path: []const u8,
    env: std.process.Environ.Map,

    fn init(gpa: Allocator, init_args: []const []const u8) !Repo {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const path = try std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
        errdefer gpa.free(path);

        var env = try testing.environ.createMap(gpa);
        errdefer env.deinit();
        try isolateGit(&env);

        var argv: std.ArrayList([]const u8) = .empty;
        defer argv.deinit(gpa);
        try argv.appendSlice(gpa, &.{ "git", "init", "-q" });
        try argv.appendSlice(gpa, init_args);
        try argv.append(gpa, path);
        try runGit(gpa, &env, ".", argv.items);
        return .{ .tmp = tmp, .path = path, .env = env };
    }

    fn deinit(r: *Repo, gpa: Allocator) void {
        r.env.deinit();
        gpa.free(r.path);
        r.tmp.cleanup();
    }

    fn open(r: *Repo, gpa: Allocator) !GitProcess {
        return GitProcess.open(io, gpa, .{ .path = r.path, .environ_map = &r.env });
    }

    /// `origin` is `hub`, by absolute path.
    fn addOrigin(r: *Repo, gpa: Allocator, hub: *const Repo) !void {
        const cwd = try std.process.currentPathAlloc(io, gpa);
        defer gpa.free(cwd);
        const url = try std.fmt.allocPrint(gpa, "{s}/{s}", .{ cwd, hub.path });
        defer gpa.free(url);
        try runGit(gpa, &r.env, r.path, &.{ "git", "remote", "add", "origin", url });
    }
};

/// Deterministic identity, no user/system config influence.
fn isolateGit(env: *std.process.Environ.Map) !void {
    try env.put("GIT_CONFIG_NOSYSTEM", "1");
    try env.put("GIT_CONFIG_GLOBAL", "/dev/null");
    try env.put("GIT_AUTHOR_NAME", "Test Author");
    try env.put("GIT_AUTHOR_EMAIL", "author@example.invalid");
    try env.put("GIT_AUTHOR_DATE", "1700000000 +0100");
    try env.put("GIT_COMMITTER_NAME", "Test Author");
    try env.put("GIT_COMMITTER_EMAIL", "author@example.invalid");
    try env.put("GIT_COMMITTER_DATE", "1700000000 +0100");
}

fn runGit(
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    cwd: []const u8,
    argv: []const []const u8,
) !void {
    const result = try std.process.run(gpa, io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
    });
    defer gpa.free(result.stdout);
    defer gpa.free(result.stderr);
    if (result.term != .exited or result.term.exited != 0) {
        std.debug.print("git failed: {s}\n", .{result.stderr});
        return error.GitFailed;
    }
}

const sig: object.Signature = .{
    .name = "T",
    .email = "t@example.invalid",
    .time = 1700000000,
    .tz_offset_minutes = 60,
};

fn commitBytes(
    arena: Allocator,
    format: object.ObjectFormat,
    parents: []const Oid,
    msg: []const u8,
) ![]u8 {
    const c: object.Commit = .{
        .tree = object.emptyTree(format),
        .parents = parents,
        .author = sig,
        .committer = sig,
        .message = msg,
    };
    return c.serializeAlloc(arena);
}

test "open" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var git = try repo.open(gpa);
    defer git.close();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(object.ObjectFormat.sha1, git.objectFormat());
    const who = (try git.identity(arena)).author;
    try testing.expectEqualStrings("Test Author", who.name);
    try testing.expectEqualStrings("author@example.invalid", who.email);
    try testing.expectEqual(@as(i64, 1700000000), who.time);
    try testing.expectEqual(@as(i16, 60), who.tz_offset_minutes);

    // A plain directory, with discovery stopped above it.
    var plain = testing.tmpDir(.{});
    defer plain.cleanup();
    const plain_path = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{plain.sub_path});
    const cwd = try std.process.currentPathAlloc(io, arena);
    var env = try repo.env.clone(gpa);
    defer env.deinit();
    try env.put(
        "GIT_CEILING_DIRECTORIES",
        try std.fmt.allocPrint(arena, "{s}/.zig-cache/tmp", .{cwd}),
    );
    try testing.expectError(
        error.NotARepository,
        GitProcess.open(io, gpa, .{ .path = plain_path, .environ_map = &env }),
    );
    // A path that doesn't exist: not "could not run git".
    try testing.expectError(
        error.NotARepository,
        GitProcess.open(io, gpa, .{ .path = "/nonexistent/issuez-test", .environ_map = &env }),
    );
}

test "the git binary is configurable" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A wrapper that logs each command, so the test sees which git ran:
    // the commands and the long-lived sessions alike.
    var bin = testing.tmpDir(.{});
    defer bin.cleanup();
    const cwd = try std.process.currentPathAlloc(io, arena);
    const dir = try std.fmt.allocPrint(arena, "{s}/.zig-cache/tmp/{s}", .{ cwd, bin.sub_path });
    const script = try std.fmt.allocPrint(
        arena,
        "#!/bin/sh\necho \"$1\" >> '{s}/log'\nexec git \"$@\"\n",
        .{dir},
    );
    try bin.dir.writeFile(io, .{
        .sub_path = "git-wrapper",
        .data = script,
        .flags = .{ .permissions = .executable_file },
    });
    const wrapper = try std.fmt.allocPrint(arena, "{s}/git-wrapper", .{dir});

    var git = try GitProcess.open(io, gpa, .{
        .path = repo.path,
        .environ_map = &repo.env,
        .git = wrapper,
    });
    defer git.close();
    _ = try git.writeObject(.blob, "hello\n");
    _ = try git.resolveRef("refs/heads/none");
    const log = try bin.dir.readFileAlloc(io, "log", arena, .limited(1 << 16));
    for ([_][]const u8{ "version", "hash-object", "cat-file" }) |command| {
        if (std.mem.indexOf(u8, log, command) == null) {
            std.debug.print("{s} didn't run through the wrapper:\n{s}", .{ command, log });
            return error.TestUnexpectedResult;
        }
    }

    try testing.expectError(error.GitSpawnFailed, GitProcess.open(io, gpa, .{
        .path = repo.path,
        .environ_map = &repo.env,
        .git = "/nonexistent/git",
    }));
}

test "open without a terminal: no git on PATH fails, leaving no fd open" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var env = try repo.env.clone(gpa);
    defer env.deinit();
    try env.put("PATH", "/nonexistent/issuez-test");
    const probe = struct {
        fn fd() !std.posix.fd_t {
            const f = try std.Io.Dir.openFileAbsolute(io, "/dev/null", .{});
            defer f.close(io);
            return f.handle;
        }
    };
    const before = try probe.fd();
    for (0..3) |_| try testing.expectError(
        error.GitSpawnFailed,
        GitProcess.open(io, gpa, .{ .path = repo.path, .environ_map = &env, .no_terminal = true }),
    );
    try testing.expectEqual(before, try probe.fd());
}

test "cat-file session" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var git = try repo.open(gpa);
    defer git.close();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const n = 300;
    var oids: [n]Oid = undefined;
    var datas: [n][]u8 = undefined;
    var parent: ?Oid = null;
    for (0..n) |i| {
        const body: [100]u8 = @splat('x');
        const msg = try std.fmt.allocPrint(arena, "Commit {d}\n\n{s}\n", .{ i, &body });
        const parents: []const Oid = if (parent) |p| &.{p} else &.{};
        datas[i] = try commitBytes(arena, .sha1, parents, msg);
        oids[i] = try git.writeObject(.commit, datas[i]);
        try testing.expect(oids[i].eql(object.hashObject(.sha1, .commit, datas[i])));
        parent = oids[i];
    }
    // Written through one `hash-object` session.
    try testing.expect(git.hash_objects[@backingInt(object.ObjectKind.commit)] != null);
    // Interleave reads in reverse order through the same session.
    var i: usize = n;
    while (i > 0) {
        i -= 1;
        const o = (try git.readObject(arena, oids[i])).?;
        try testing.expectEqual(object.ObjectKind.commit, o.kind);
        try testing.expectEqualStrings(datas[i], o.data);
    }
    const session = git.cat_file;
    try testing.expect(session != null);
    _ = (try git.readObject(arena, oids[0])).?;
    try testing.expect(git.cat_file == session); // still the same process

    // A large object (bigger than the session's read buffer).
    const big_msg = try arena.alloc(u8, 300 * 1024);
    @memset(big_msg, 'b');
    big_msg[big_msg.len - 1] = '\n';
    const big = try commitBytes(arena, .sha1, &.{}, big_msg);
    const big_oid = try git.writeObject(.commit, big);
    try testing.expectEqualStrings(big, (try git.readObject(arena, big_oid)).?.data);

    const missing = try Oid.parseHex(.sha1, "0123456789abcdef0123456789abcdef01234567");
    try testing.expect(try git.readObject(arena, missing) == null);
    // The session survives a miss.
    try testing.expectEqualStrings(datas[5], (try git.readObject(arena, oids[5])).?.data);

    // Many at once: more than go out before an answer is read, answers
    // larger than a pipe holds among them, missing ones, one twice.
    var many: std.ArrayList(Oid) = .empty;
    for (0..n) |k| {
        try many.append(arena, oids[n - 1 - k]);
        if (k % 50 == 0) try many.appendSlice(arena, &.{ big_oid, missing, big_oid });
    }
    const found = try git.readObjects(arena, many.items);
    try testing.expectEqual(many.items.len, found.len);
    for (many.items, found) |oid, o| {
        const one = try git.readObject(arena, oid);
        try testing.expectEqual(one == null, o == null);
        if (o) |x| try testing.expectEqualStrings(one.?.data, x.data);
    }
    try testing.expect(git.cat_file == session);
    try testing.expectEqual(0, (try git.readObjects(arena, &.{})).len);

    // Failing halfway leaves no answers for the next read.
    var failing: testing.FailingAllocator = .init(arena, .{ .fail_index = 40 });
    try testing.expectError(
        error.OutOfMemory,
        git.readObjects(failing.allocator(), many.items),
    );
    try testing.expectEqualStrings(datas[7], (try git.readObject(arena, oids[7])).?.data);

    // git itself accepts every object we wrote.
    try runGit(gpa, &repo.env, repo.path, &.{ "git", "fsck", "--strict", "--no-dangling" });
}

test "cached reads: config and refs read once, again after this backend's own writes" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var git = try GitProcess.open(io, gpa, .{
        .path = repo.path,
        .environ_map = &repo.env,
        .cache_reads = true,
    });
    defer git.close();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const c1 = try git.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "one\n"));
    const a = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const b = "refs/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f";
    try testing.expectEqual(@as(usize, 0), (try git.listRefs(arena, "refs/issues/")).len);
    const before = git.readGeneration().?;
    // Another process's write isn't seen until this backend writes.
    const c1_hex = c1.hex();
    try runGit(gpa, &repo.env, repo.path, &.{ "git", "update-ref", a, c1_hex.slice() });
    try testing.expectEqual(@as(usize, 0), (try git.listRefs(arena, "refs/issues/")).len);
    try git.updateRefs(&.{.{ .name = b, .op = .{ .create = c1 } }});
    try testing.expect(git.readGeneration().? != before);
    try testing.expectEqual(@as(usize, 2), (try git.listRefs(arena, "refs/issues/")).len);
    // for-each-ref's patterns: the ref, or those under it up to a slash.
    try testing.expectEqual(@as(usize, 2), (try git.listRefs(arena, "refs/issues")).len);
    try testing.expectEqual(@as(usize, 0), (try git.listRefs(arena, "refs/issue")).len);
    try testing.expectEqual(@as(usize, 1), (try git.listRefs(arena, a)).len);

    try testing.expect(try git.configGet(arena, "issue.remote") == null);
    try runGit(gpa, &repo.env, repo.path, &.{ "git", "config", "issue.remote", "origin" });
    try testing.expect(try git.configGet(arena, "issue.remote") == null);
    // The whole list too, from the same read.
    for (try git.configList(arena)) |e| try testing.expect(!std.mem.eql(u8, e.key, "issue.remote"));
    try git.configAdd("remote.Up.url", "u1");
    try git.configAdd("remote.Up.url", "u2");
    try testing.expectEqualStrings("origin", (try git.configGet(arena, "issue.remote")).?);
    // Section and name in any case, the subsection as written; the last.
    try testing.expectEqualStrings("origin", (try git.configGet(arena, "Issue.REMOTE")).?);
    try testing.expectEqualStrings("u2", (try git.configGet(arena, "remote.Up.url")).?);
    try testing.expect(try git.configGet(arena, "remote.up.url") == null);
    const all = try git.configGetAll(arena, "remote.Up.URL");
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("u1", all[0]);
    try git.configUnsetValue("remote.Up.url", "u2");
    try testing.expectEqualStrings("u1", (try git.configGet(arena, "remote.Up.url")).?);

    // The identity once; its time as git's (fixed here by GIT_*_DATE).
    const one = try git.identity(arena);
    const two = try git.identity(arena);
    try testing.expectEqualStrings(one.author.email, two.author.email);
    try testing.expectEqual(one.committer.time, two.committer.time);

    // Commits once read stay read, gone from disk or not; blobs aren't kept.
    const blob = try git.writeObject(.blob, "data\n");
    for ([_]Oid{ c1, blob }) |oid| {
        try testing.expect(try git.readObject(arena, oid) != null);
        const hex = oid.hex();
        const loose = try std.fmt.allocPrint(arena, "{s}/.git/objects/{s}/{s}", .{
            repo.path, hex.slice()[0..2], hex.slice()[2..],
        });
        try std.Io.Dir.cwd().deleteFile(io, loose);
    }
    const kept = (try git.readObject(arena, c1)).?;
    try testing.expectEqual(object.ObjectKind.commit, kept.kind);
    try testing.expectEqualStrings(try commitBytes(arena, .sha1, &.{}, "one\n"), kept.data);
    try testing.expect(try git.readObject(arena, blob) == null);
    // Together too: what was read, what is gone, what is new.
    const c2 = try git.writeObject(.commit, try commitBytes(arena, .sha1, &.{c1}, "two\n"));
    const both = try git.readObjects(arena, &.{ c1, blob, c2 });
    try testing.expectEqualStrings(kept.data, both[0].?.data);
    try testing.expect(both[1] == null);
    try testing.expect(both[2] != null);
}

test "cached reads: a command's listing of the issues sees refs written past it" {
    // Sync's probe listed them before the merge, which writes refs with
    // the backend: the mirror then took the clone for empty, and imported
    // the forge's issues again.
    // With cached reads (the CLI's) and without (the library's default).
    for ([_]bool{ true, false }) |cache_reads| {
        const gpa = testing.allocator;
        var repo = try Repo.init(gpa, &.{});
        defer repo.deinit(gpa);
        var git = try GitProcess.open(io, gpa, .{
            .path = repo.path,
            .environ_map = &repo.env,
            .cache_reads = cache_reads,
        });
        defer git.close();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var listing: issuez.Repo(GitProcess).Listing = .{};
        var listed = issuez.Repo(GitProcess).init(&git);
        listed.call.listing = &listing;
        try testing.expectEqual(@as(usize, 0), (try listed.loadAll(arena)).len);
        // As the merge writes: through the backend, not this `Repo`.
        _ = try issuez.Repo(GitProcess).init(&git).create(arena, .{ .title = "Merged" }, .{});
        const all = try listed.loadAll(arena);
        try testing.expectEqual(@as(usize, 1), all.len);
        try testing.expectEqualStrings("Merged", all[0].title);

        // Another backend (a preview's), at the same generation: its own.
        var other_repo = try Repo.init(gpa, &.{});
        defer other_repo.deinit(gpa);
        var other = try GitProcess.open(io, gpa, .{
            .path = other_repo.path,
            .environ_map = &other_repo.env,
            .cache_reads = cache_reads,
        });
        defer other.close();
        other.generation = git.generation;
        var elsewhere = listed;
        elsewhere.backend = &other;
        try testing.expectEqual(@as(usize, 0), (try elsewhere.loadAll(arena)).len);
    }
}

test "ref transactions" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var git = try repo.open(gpa);
    defer git.close();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const c1 = try git.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "one\n"));
    const c2 = try git.writeObject(.commit, try commitBytes(arena, .sha1, &.{c1}, "two\n"));
    const a = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const b = "refs/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f";

    try testing.expect(try git.resolveRef(a) == null);
    try git.updateRefs(&.{.{ .name = a, .op = .{ .create = c1 } }});
    try testing.expect((try git.resolveRef(a)).?.eql(c1));

    // Creating an existing ref is a conflict.
    try testing.expectError(
        error.RefConflict,
        git.updateRefs(&.{.{ .name = a, .op = .{ .create = c2 } }}),
    );
    // Stale expectation is a conflict and changes nothing.
    try testing.expectError(
        error.RefConflict,
        git.updateRefs(&.{.{ .name = a, .op = .{ .update = .{ .new = c2, .old = c2 } } }}),
    );
    try testing.expect((try git.resolveRef(a)).?.eql(c1));

    // All or nothing: the failing verify must roll back the create of `b`.
    try testing.expectError(error.RefConflict, git.updateRefs(&.{
        .{ .name = b, .op = .{ .create = c1 } },
        .{ .name = a, .op = .{ .verify = c2 } },
    }));
    try testing.expect(try git.resolveRef(b) == null);

    // A passing verify (guard read) alongside an update.
    try git.updateRefs(&.{
        .{ .name = b, .op = .{ .create = c2 } },
        .{ .name = a, .op = .{ .verify = c1 } },
    });

    const refs = try git.listRefs(arena, "refs/issues/");
    try testing.expectEqual(@as(usize, 2), refs.len);
    try testing.expectEqualStrings(a, refs[0].name);
    try testing.expectEqualStrings(b, refs[1].name);
    try testing.expectEqual(@as(usize, 0), (try git.listRefs(arena, "refs/milestones/")).len);

    try git.updateRefs(&.{.{ .name = a, .op = .{ .delete = c1 } }});
    try testing.expect(try git.resolveRef(a) == null);
    try testing.expectError(
        error.RefConflict,
        git.updateRefs(&.{.{ .name = a, .op = .{ .verify = c1 } }}),
    );
}

test "config lookup" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    try runGit(
        gpa,
        &repo.env,
        repo.path,
        &.{ "git", "config", "issue.workflowStates", "backlog,ready,done" },
    );
    var git = try repo.open(gpa);
    defer git.close();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try testing.expectEqualStrings(
        "backlog,ready,done",
        (try git.configGet(arena_state.allocator(), "issue.workflowStates")).?,
    );
    try testing.expect(try git.configGet(arena_state.allocator(), "issue.doesNotExist") == null);
}

test "the work tree's own file: written whole, read back; none in a bare clone" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var git = try repo.open(gpa);
    defer git.close();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect(try git.repoFile(a, ".gitissuez") == null);
    try testing.expect(try git.writeRepoFile(a, ".gitissuez", "[mirrors]\n\tprimary = github\n"));
    try testing.expectEqualStrings(
        "[mirrors]\n\tprimary = github\n",
        (try git.repoFile(a, ".gitissuez")).?,
    );
    // Committed, then deleted here: gone, not HEAD's.
    try runGit(gpa, &repo.env, repo.path, &.{ "git", "add", ".gitissuez" });
    try runGit(gpa, &repo.env, repo.path, &.{ "git", "commit", "-q", "-m", "mirrors" });
    const file = try std.fs.path.join(a, &.{ repo.path, ".gitissuez" });
    try std.Io.Dir.cwd().deleteFile(testing.io, file);
    try testing.expect(try git.repoFile(a, ".gitissuez") == null);

    var bare = try Repo.init(gpa, &.{"--bare"});
    defer bare.deinit(gpa);
    var bare_git = try bare.open(gpa);
    defer bare_git.close();
    try testing.expect(!try bare_git.writeRepoFile(a, ".gitissuez", "x"));
    try testing.expect(try bare_git.repoFile(a, ".gitissuez") == null);
}

test "GitSim agrees with git" {
    const gpa = testing.allocator;
    for ([_]object.ObjectFormat{ .sha1, .sha256 }) |format| {
        var repo = try Repo.init(
            gpa,
            if (format == .sha256) &.{"--object-format=sha256"} else &.{},
        );
        defer repo.deinit(gpa);
        var git = try repo.open(gpa);
        defer git.close();
        try testing.expectEqual(format, git.objectFormat());

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var world: GitSim.World = .{ .format = format, .clones = &.{.{ .name = "a" }} };
        var sim = try GitSim.init(arena, &world, 0);

        // root - left -+- m1 (left,right)
        //      \ right +- m2 (right,left)   criss-cross between m1 and m2
        const Spec = struct { msg: []const u8, parents: []const usize };
        const specs = [_]Spec{
            .{ .msg = "root\n", .parents = &.{} },
            .{ .msg = "left\n", .parents = &.{0} },
            .{ .msg = "right\n", .parents = &.{0} },
            .{ .msg = "m1\n", .parents = &.{ 1, 2 } },
            .{ .msg = "m2\n", .parents = &.{ 2, 1 } },
            .{ .msg = "tip1\n", .parents = &.{3} },
            .{ .msg = "tip2\n", .parents = &.{4} },
        };
        var oids: [specs.len]Oid = undefined;
        for (specs, 0..) |s, i| {
            var parents: [2]Oid = undefined;
            for (s.parents, 0..) |p, j| parents[j] = oids[p];
            const data = try commitBytes(arena, format, parents[0..s.parents.len], s.msg);
            const real = try git.writeObject(.commit, data);
            const simulated = try sim.writeObject(.commit, data);
            try testing.expect(real.eql(simulated));
            oids[i] = real;
        }
        for (oids) |x| for (oids) |y| {
            try testing.expectEqual(try git.isAncestor(x, y), try sim.isAncestor(x, y));
            const real_bases = try git.mergeBases(arena, x, y);
            const sim_bases = try sim.mergeBases(arena, x, y);
            try testing.expectEqual(real_bases.len, sim_bases.len);
            for (real_bases, sim_bases) |rb, sb| try testing.expect(rb.eql(sb));
        };
        const criss = try git.mergeBases(arena, oids[5], oids[6]);
        try testing.expectEqual(@as(usize, 2), criss.len);
    }
}

const CodeFile = struct { path: []const u8, data: []const u8, mode: u32 = 0o100644 };

/// A commit with these files, at the top or one directory down.
fn codeCommit(
    arena: Allocator,
    backend: anytype,
    parents: []const Oid,
    msg: []const u8,
    files: []const CodeFile,
) !Oid {
    const Entry = object.Tree.Entry;
    var top: std.ArrayList(Entry) = .empty;
    var dirs: std.array_hash_map.String(std.ArrayList(Entry)) = .empty;
    for (files) |f| {
        const oid = try backend.writeObject(.blob, f.data);
        const slash = std.mem.findScalar(u8, f.path, '/') orelse {
            try top.append(arena, .{ .name = f.path, .oid = oid, .mode = f.mode });
            continue;
        };
        const dir = try dirs.getOrPutValue(arena, f.path[0..slash], .empty);
        try dir.value_ptr.append(arena, .{
            .name = f.path[slash + 1 ..],
            .oid = oid,
            .mode = f.mode,
        });
    }
    for (dirs.keys(), dirs.values()) |name, entries| try top.append(arena, .{
        .name = name,
        .oid = try backend.writeObject(
            .tree,
            try object.Tree.serializeAlloc(arena, entries.items),
        ),
        .mode = Entry.dir_mode,
    });
    const c: object.Commit = .{
        .tree = try backend.writeObject(.tree, try object.Tree.serializeAlloc(arena, top.items)),
        .parents = parents,
        .author = sig,
        .committer = sig,
        .message = msg,
    };
    return backend.writeObject(.commit, try c.serializeAlloc(arena));
}

fn diffText(arena: Allocator, d: issuez.backend.diff.Diff) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    try issuez.backend.diff.write(d, &w.writer);
    return w.written();
}

test "the code: diffs, ranges and merges, GitSim as git" {
    const gpa = testing.allocator;
    for ([_]object.ObjectFormat{ .sha1, .sha256 }) |format| {
        var repo = try Repo.init(
            gpa,
            if (format == .sha256) &.{"--object-format=sha256"} else &.{},
        );
        defer repo.deinit(gpa);
        // What users set that would change how a diff reads.
        for ([_][2][]const u8{
            .{ "diff.suppressBlankEmpty", "true" }, .{ "diff.noprefix", "true" },
            .{ "color.ui", "always" },              .{ "core.quotePath", "true" },
            .{ "diff.context", "0" },               .{ "diff.external", "false" },
        }) |kv| try runGit(gpa, &repo.env, repo.path, &.{ "git", "config", kv[0], kv[1] });
        var git = try repo.open(gpa);
        defer git.close();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var world: GitSim.World = .{ .format = format, .clones = &.{.{ .name = "a" }} };
        var sim = try GitSim.init(arena, &world, 0);

        const one = [_]CodeFile{
            .{ .path = "bin", .data = "x\x00y" },
            .{ .path = "gone", .data = "bye\n" },
            .{ .path = "link", .data = "main.zig", .mode = 0o120000 },
            .{ .path = "old name", .data = "a\nb\nc\nd\n" },
            .{ .path = "src/main.zig", .data = "1\n\n3\n4\n5\n6\n7\n8\n9\n10\n11\n12" },
            .{ .path = "t\tab\"q", .data = "x" },
        };
        const two = [_]CodeFile{
            .{ .path = "bin", .data = "x\x00z" },
            .{ .path = "empty", .data = "" },
            .{ .path = "link", .data = "a file now\n" },
            .{ .path = "src/caf\u{e9} b", .data = "a\nb\nc\nd\n" },
            .{ .path = "src/main.zig", .data = "1\n\n-- 3\n4\n5\n6\n7\n8\n9\n10\n11\n12\n" },
            .{ .path = "t\tab\"q", .data = "y\n", .mode = 0o100755 },
        };
        const main_only = [_]CodeFile{ one[0], one[1], one[2], one[3], one[4], .{
            .path = "t\tab\"q",
            .data = "other",
        } };
        const elsewhere = one ++ [_]CodeFile{.{ .path = "src/new.zig", .data = "new\n" }};
        const make = struct {
            fn make(
                a: Allocator,
                g: *GitProcess,
                s: *GitSim,
                parents: []const Oid,
                msg: []const u8,
                files: []const CodeFile,
            ) !Oid {
                const x = try codeCommit(a, g, parents, msg, files);
                try testing.expect(x.eql(try codeCommit(a, s, parents, msg, files)));
                return x;
            }
        }.make;
        const root = try make(arena, &git, &sim, &.{}, "root\n", &one);
        const next = try make(arena, &git, &sim, &.{root}, "next\n", &two);
        const clash = try make(arena, &git, &sim, &.{root}, "clash\n", &main_only);
        const fine = try make(arena, &git, &sim, &.{root}, "fine\n", &elsewhere);

        for ([_][2]?Oid{ .{ root, next }, .{ next, root }, .{ null, next }, .{ root, root } }) |p| {
            const real = try git.diffCommits(arena, p[0], p[1].?, .{});
            const simulated = try sim.diffCommits(arena, p[0], p[1].?, .{});
            const from = p[0] orelse object.emptyTree(format);
            const want = try std.process.run(arena, io, .{
                .argv = &.{
                    "git",                           "-c",
                    "core.quotePath=false",          "-c",
                    "diff.noprefix=false",           "-c",
                    "core.abbrev=7",                 "-c",
                    "diff.suppressBlankEmpty=false", "diff-tree",
                    "-r",                            "-M",
                    "-p",                            "--no-color",
                    "--no-ext-diff",                 try from.hexAlloc(arena),
                    try p[1].?.hexAlloc(arena),
                },
                .cwd = .{ .path = repo.path },
                .environ_map = &repo.env,
            });
            try testing.expectEqualStrings(want.stdout, try diffText(arena, real));
            try testing.expectEqualStrings(want.stdout, try diffText(arena, simulated));
            const counted = try git.diffCommits(arena, p[0], p[1].?, .{ .hunks = false });
            try testing.expectEqual(real.files.len, counted.files.len);
            try testing.expectEqual(real.added(), counted.added());
            try testing.expectEqual(real.added(), simulated.added());
            try testing.expectEqual(real.deleted(), simulated.deleted());
        }
        // One file of many, by a name git would take for a pattern.
        for ([_][]const u8{ "t\tab\"q", "src/main.zig", "src", "*" }) |path| {
            const o: issuez.backend.diff.Options = .{ .paths = &.{path}, .context = 1 };
            const real = try git.diffCommits(arena, root, next, o);
            if (std.mem.eql(u8, path, "src")) {
                try testing.expectEqual(@as(usize, 2), real.files.len);
                continue;
            }
            const simulated = try sim.diffCommits(arena, root, next, o);
            try testing.expectEqualStrings(
                try diffText(arena, real),
                try diffText(arena, simulated),
            );
        }

        const top = try make(arena, &git, &sim, &.{next}, "top\n", &one);
        const joined = try make(arena, &git, &sim, &.{ fine, top }, "join\n", &two);
        for ([_]struct { ?Oid, u32 }{
            .{ null, 100 }, .{ root, 100 }, .{ top, 100 },
            .{ fine, 100 }, .{ joined, 9 }, .{ root, 2 },
        }) |x| {
            const real = try git.revList(arena, x[0], joined, x[1]);
            const simulated = try sim.revList(arena, x[0], joined, x[1]);
            try testing.expectEqual(real.len, simulated.len);
            if (real.len > 0) try testing.expect(real[real.len - 1].eql(joined));
        }
        const line = try git.revList(arena, root, top, 100);
        try testing.expect(line.len == 2 and line[0].eql(next) and line[1].eql(top));

        // `next` again on another base, and changed.
        const with_new = two ++ [_]CodeFile{.{ .path = "src/new.zig", .data = "new\n" }};
        const again = try make(arena, &git, &sim, &.{fine}, "next\n", &with_new);
        const other = try make(arena, &git, &sim, &.{again}, "other\n", &elsewhere);
        const old: issuez.backend.diff.Range = .{ .base = root, .head = top };
        const new: issuez.backend.diff.Range = .{ .base = fine, .head = other };
        const pairs = [_]issuez.backend.diff.RangeDiff{
            try git.rangeDiff(arena, old, new), try sim.rangeDiff(arena, old, new),
        };
        for (pairs) |r| {
            var kept: usize = 0;
            for (r.pairs) |p| if (p.change == .same) {
                kept += 1;
                try testing.expectEqualStrings("next", p.subject);
                try testing.expect(p.old.?.oid.eql(next) and p.new.?.oid.eql(again));
            };
            try testing.expectEqual(@as(usize, 1), kept);
        }
        const with_more = two ++ [_]CodeFile{.{ .path = "zz", .data = "more\n" }};
        const reworded = try make(arena, &git, &sim, &.{root}, "next\n", &with_more);
        const changed = try git.rangeDiff(arena, .{ .base = root, .head = next }, .{
            .base = root,
            .head = reworded,
        });
        try testing.expect(changed.pairs[0].change == .changed);
        try testing.expect(changed.pairs[0].diff.len > 0);

        // A comment's line, found again over real git and on disk.
        var code: issuez.code.Code(GitProcess) = .init(arena, &git);
        const at: issuez.format.review.Lines = .{ .first = 4, .last = 5 };
        const anchor = try code.anchor(next, root, .{ .path = "src/main.zig", .lines = at });
        const target: issuez.code.Target = .{ .revision = .{ .head = other, .base = fine } };
        try testing.expectEqual(at, (try code.place(anchor, root, target)).at.lines.?);
        try testing.expect(try code.place(anchor, root, .work_tree) == .outdated);
        try repo.tmp.dir.createDirPath(io, "src");
        try repo.tmp.dir.writeFile(io, .{ .sub_path = "src/main.zig", .data = "4\r\n5\r\n" });
        code = .init(arena, &git);
        const on_disk = try code.place(anchor, root, .work_tree);
        try testing.expectEqual(@as(u32, 1), on_disk.at.lines.?.first);

        // Merges need a newer git than the rest.
        const Merge = issuez.backend.contract.Merge;
        const ours: Merge = .{ .ours = next, .theirs = fine };
        const real = git.mergeCommits(arena, ours) catch |e| switch (e) {
            error.MergeUnsupported => continue,
            else => return e,
        };
        const simulated = try sim.mergeCommits(arena, ours);
        try testing.expect(real.tree.eql(simulated.tree));
        const picked: Merge = .{ .ours = fine, .theirs = top, .base = next };
        const real_pick = try git.mergeCommits(arena, picked);
        const sim_pick = try sim.mergeCommits(arena, picked);
        try testing.expect(real_pick.tree.eql(sim_pick.tree));
        const clashing: Merge = .{ .ours = next, .theirs = clash };
        const real_clash = (try git.mergeCommits(arena, clashing)).conflicts;
        const sim_clash = (try sim.mergeCommits(arena, clashing)).conflicts;
        try testing.expectEqual(@as(usize, 1), real_clash.len);
        try testing.expectEqualStrings("t\tab\"q", real_clash[0]);
        try testing.expectEqual(@as(usize, 1), sim_clash.len);
        try testing.expectEqualStrings(real_clash[0], sim_clash[0]);
    }
}

test "push and fetch" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var hub = try Repo.init(gpa, &.{"--bare"});
    defer hub.deinit(gpa);
    var a = try Repo.init(gpa, &.{});
    defer a.deinit(gpa);
    var b = try Repo.init(gpa, &.{});
    defer b.deinit(gpa);
    try a.addOrigin(gpa, &hub);
    try b.addOrigin(gpa, &hub);

    var ga = try a.open(gpa);
    defer ga.close();
    var gb = try b.open(gpa);
    defer gb.close();
    const remotes = try ga.remoteNames(arena);
    try testing.expectEqual(@as(usize, 1), remotes.len);
    try testing.expectEqualStrings("origin", remotes[0]);

    const name = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const root = try ga.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "root\n"));
    try ga.updateRefs(&.{.{ .name = name, .op = .{ .create = root } }});
    const spec = name ++ ":" ++ name;
    const first = try ga.push(arena, "origin", &.{spec}, .{ .atomic = true });
    try testing.expectEqual(@as(usize, 1), first.refs.len);
    try testing.expectEqual(issuez.backend.contract.PushedRef.Status.ok, first.refs[0].status);
    const again = try ga.push(arena, "origin", &.{spec}, .{ .atomic = true });
    try testing.expectEqual(
        issuez.backend.contract.PushedRef.Status.up_to_date,
        again.refs[0].status,
    );

    // b fetches into staging, builds on it, pushes.
    try gb.fetch(arena, "origin", &.{"+refs/issues/*:refs/remotes/origin/issues/*"}, .{});
    const staged_name = "refs/remotes/origin/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const staged = (try gb.resolveRef(staged_name)).?;
    try testing.expect(staged.eql(root));
    const b_child = try gb.writeObject(
        .commit,
        try commitBytes(arena, .sha1, &.{root}, "from b\n"),
    );
    try gb.updateRefs(&.{.{ .name = name, .op = .{ .create = b_child } }});
    try testing.expect(!(try gb.push(arena, "origin", &.{spec}, .{ .atomic = true })).rejected());

    // a's diverging commit is not a fast-forward: rejected, and with
    // --atomic the other ref in the same push isn't applied either.
    const a_child = try ga.writeObject(
        .commit,
        try commitBytes(arena, .sha1, &.{root}, "from a\n"),
    );
    try ga.updateRefs(&.{.{ .name = name, .op = .{ .update = .{ .new = a_child, .old = root } } }});
    const other = "refs/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f";
    try ga.updateRefs(&.{.{ .name = other, .op = .{ .create = root } }});
    const rejected = try ga.push(
        arena,
        "origin",
        &.{ spec, other ++ ":" ++ other },
        .{ .atomic = true },
    );
    try testing.expect(rejected.rejected());
    try gb.fetch(arena, "origin", &.{"+refs/issues/*:refs/remotes/origin/issues/*"}, .{});
    const other_staged = "refs/remotes/origin/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f";
    try testing.expect(try gb.resolveRef(other_staged) == null);

    // An unknown remote is a fetch failure with git's explanation kept.
    try testing.expectError(
        error.FetchFailed,
        ga.fetch(arena, "nosuchremote", &.{"+refs/issues/*:refs/remotes/x/issues/*"}, .{}),
    );
    try testing.expect(ga.lastStderr().len > 0);
}

test "object writes ignore attributes and filters" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A clean filter and eol conversion for every path, the temp files
    // included. The object has to be the bytes, as with `--stdin`.
    const attributes = try std.fs.path.join(arena, &.{ repo.path, ".git", "info", "attributes" });
    try std.Io.Dir.cwd().writeFile(
        io,
        .{ .sub_path = attributes, .data = "* filter=up text eol=crlf\n" },
    );
    try runGit(gpa, &repo.env, repo.path, &.{ "git", "config", "filter.up.clean", "tr a-z A-Z" });
    // A temp file a dead process left behind a day ago is swept.
    const tmp = try std.fs.path.join(arena, &.{ repo.path, ".git", "issuez", "tmp" });
    try std.Io.Dir.cwd().createDirPath(io, tmp);
    const stale = try std.fs.path.join(arena, &.{ tmp, "object-stale" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = stale, .data = "x" });
    try runGit(gpa, &repo.env, ".", &.{ "touch", "-t", "202001010000", stale });

    var git = try repo.open(gpa);
    defer git.close();
    const data = "hello\nworld\n";
    const oid = try git.writeObject(.blob, data);
    try testing.expect(oid.eql(object.hashObject(.sha1, .blob, data)));
    try testing.expectEqualStrings(data, (try git.readObject(arena, oid)).?.data);
    // Through the session, not the one-off fallback (which drops it).
    try testing.expect(git.hash_objects[@backingInt(object.ObjectKind.blob)] != null);
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, stale, .{}));
}

test "a ref to a missing object still resolves" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var git = try repo.open(gpa);
    defer git.close();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const oid = try git.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "root\n"));
    try git.updateRefs(&.{.{ .name = name, .op = .{ .create = oid } }});
    const hex = oid.hex();
    const loose = try std.fmt.allocPrint(arena, "{s}/.git/objects/{s}/{s}", .{
        repo.path, hex.slice()[0..2], hex.slice()[2..],
    });
    try std.Io.Dir.cwd().deleteFile(io, loose);

    // cat-file says "missing" for both; the ref is there, its object isn't.
    try testing.expect((try git.resolveRef(name)).?.eql(oid));
    try testing.expect(try git.readObject(arena, oid) == null);
    try testing.expect(
        try git.resolveRef("refs/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f") == null,
    );
}

test "fetch with prune" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var hub = try Repo.init(gpa, &.{});
    defer hub.deinit(gpa);
    var b = try Repo.init(gpa, &.{});
    defer b.deinit(gpa);
    try b.addOrigin(gpa, &hub);

    var gh = try hub.open(gpa);
    defer gh.close();
    var gb = try b.open(gpa);
    defer gb.close();
    const one = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const two = "refs/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f";
    const root = try gh.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "root\n"));
    try gh.updateRefs(&.{
        .{ .name = one, .op = .{ .create = root } },
        .{ .name = two, .op = .{ .create = root } },
    });

    const specs: []const []const u8 = &.{
        "+refs/issues/*:refs/issuez-sync/origin/seen/issues/*",
        "+refs/milestones/*:refs/issuez-sync/origin/seen/milestones/*",
    };
    try gb.fetch(arena, "origin", specs, .{ .prune = true });
    try testing.expectEqual(@as(usize, 2), (try gb.listRefs(arena, "refs/issuez-sync/")).len);
    // Refs outside the destinations stay.
    try gb.updateRefs(
        &.{.{ .name = "refs/issuez-sync/origin/merged/issues/x", .op = .{ .create = root } }},
    );

    try gh.updateRefs(&.{.{ .name = two, .op = .{ .delete = root } }});
    try gb.fetch(arena, "origin", specs, .{ .prune = true });
    const left = try gb.listRefs(arena, "refs/issuez-sync/");
    try testing.expectEqual(@as(usize, 2), left.len);
    try testing.expectEqualStrings("refs/issuez-sync/origin/merged/issues/x", left[0].name);
    try testing.expectEqualStrings(
        "refs/issuez-sync/origin/seen/issues/" ++ one["refs/issues/".len..],
        left[1].name,
    );
}

test "leased push replaces and deletes, and refuses a stale lease" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const LeasedRef = issuez.backend.contract.LeasedRef;

    var hub = try Repo.init(gpa, &.{"--bare"});
    defer hub.deinit(gpa);
    var a = try Repo.init(gpa, &.{});
    defer a.deinit(gpa);
    try a.addOrigin(gpa, &hub);
    var ga = try a.open(gpa);
    defer ga.close();

    const name = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const gone = "refs/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f";
    const old = try ga.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "old\n"));
    try ga.updateRefs(&.{
        .{ .name = name, .op = .{ .create = old } },
        .{ .name = gone, .op = .{ .create = old } },
    });
    _ = try ga.push(
        arena,
        "origin",
        &.{ name ++ ":" ++ name, gone ++ ":" ++ gone },
        .{ .atomic = true },
    );

    // Not a fast-forward: only a lease replaces it.
    const new = try ga.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "new\n"));
    try ga.updateRefs(&.{.{ .name = name, .op = .{ .update = .{ .new = new, .old = old } } }});
    const stale = try ga.pushLeased(arena, "origin", &[_]LeasedRef{
        .{ .src = name, .dst = name, .expect = new },
        .{ .src = null, .dst = gone, .expect = old },
    });
    try testing.expect(stale.rejected());
    var gh = try hub.open(gpa);
    defer gh.close();
    try testing.expect((try gh.resolveRef(gone)).?.eql(old));

    const done = try ga.pushLeased(arena, "origin", &[_]LeasedRef{
        .{ .src = name, .dst = name, .expect = old },
        .{ .src = null, .dst = gone, .expect = old },
    });
    try testing.expect(!done.rejected());
    gh.close();
    gh = try hub.open(gpa);
    try testing.expect((try gh.resolveRef(name)).?.eql(new));
    try testing.expect(try gh.resolveRef(gone) == null);
}

test "pre-push hook" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var hub = try Repo.init(gpa, &.{"--bare"});
    defer hub.deinit(gpa);
    var a = try Repo.init(gpa, &.{});
    defer a.deinit(gpa);
    try a.addOrigin(gpa, &hub);
    const cwd = try std.process.currentPathAlloc(io, arena);

    // The hook records the refs it is told about. It refuses while
    // `refuse` exists.
    const seen = try std.fmt.allocPrint(arena, "{s}/hook-seen", .{cwd});
    const refuse = try std.fmt.allocPrint(arena, "{s}/{s}/refuse", .{ cwd, a.path });
    const hook = try std.fmt.allocPrint(
        arena,
        "#!/bin/sh\ncat >> '{s}'\ntest ! -e '{s}'\n",
        .{ seen, refuse },
    );
    const hook_path = try std.fmt.allocPrint(arena, "{s}/.git/hooks/pre-push", .{a.path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hook_path, .data = hook });
    try runGit(gpa, &a.env, ".", &.{ "chmod", "+x", hook_path });
    defer std.Io.Dir.cwd().deleteFile(io, seen) catch {};

    var ga = try a.open(gpa);
    defer ga.close();
    const name = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const root = try ga.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "root\n"));
    try ga.updateRefs(&.{.{ .name = name, .op = .{ .create = root } }});

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = refuse, .data = "" });
    const refused = ga.push(arena, "origin", &.{name ++ ":" ++ name}, .{ .atomic = true });
    if (refused) |r| try testing.expect(r.rejected()) else |err| {
        try testing.expectEqual(error.PushFailed, err);
    }
    var gh = try hub.open(gpa);
    defer gh.close();
    try testing.expect(try gh.resolveRef(name) == null);

    try std.Io.Dir.cwd().deleteFile(io, refuse);
    const pushed = try ga.push(arena, "origin", &.{name ++ ":" ++ name}, .{ .atomic = true });
    try testing.expect(!pushed.rejected());
    const log = try std.Io.Dir.cwd().readFileAlloc(io, seen, arena, .limited(4096));
    try testing.expect(std.mem.find(u8, log, name) != null);
}

test "a pre-push hook that says a lot: the push goes, the end of it is kept" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var hub = try Repo.init(gpa, &.{"--bare"});
    defer hub.deinit(gpa);
    var a = try Repo.init(gpa, &.{});
    defer a.deinit(gpa);
    try a.addOrigin(gpa, &hub);
    // Some 200 KB on stderr, as a hook running a build and its tests does,
    // then a refusal while `refuse` exists.
    const cwd = try std.process.currentPathAlloc(io, arena);
    const refuse = try std.fmt.allocPrint(arena, "{s}/{s}/refuse", .{ cwd, a.path });
    const hook = try std.fmt.allocPrint(
        arena,
        "#!/bin/sh\ncat >/dev/null\ni=0\nwhile [ $i -lt 4000 ]; do\n" ++
            "  echo 'lint: checking a file of the build, all fine so far' >&2\n" ++
            "  i=$((i+1))\ndone\n" ++
            "if [ -e '{s}' ]; then echo 'the last word' >&2; exit 1; fi\n",
        .{refuse},
    );
    const hook_path = try std.fmt.allocPrint(arena, "{s}/.git/hooks/pre-push", .{a.path});
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = hook_path, .data = hook });
    try runGit(gpa, &a.env, ".", &.{ "chmod", "+x", hook_path });

    var ga = try a.open(gpa);
    defer ga.close();
    const name = "refs/issuez-mirror/forgejo";
    const root = try ga.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "root\n"));
    try ga.updateRefs(&.{.{ .name = name, .op = .{ .create = root } }});
    const pushed = try ga.push(arena, "origin", &.{name ++ ":" ++ name}, .{});
    try testing.expect(!pushed.rejected());
    var gh = try hub.open(gpa);
    defer gh.close();
    try testing.expect(try gh.resolveRef(name) != null);

    // Refused: what's kept for the message is the hook's last word.
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = refuse, .data = "" });
    defer std.Io.Dir.cwd().deleteFile(io, refuse) catch {};
    const next = try ga.writeObject(.commit, try commitBytes(arena, .sha1, &.{root}, "next\n"));
    try ga.updateRefs(&.{.{ .name = name, .op = .{ .update = .{ .old = root, .new = next } } }});
    if (ga.push(arena, "origin", &.{name ++ ":" ++ name}, .{})) |r| {
        try testing.expect(r.rejected());
    } else |err| try testing.expectEqual(error.PushFailed, err);
    try testing.expect(std.mem.find(u8, ga.lastStderr(), "the last word") != null);
}

test "a hung git times out" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var hub = try Repo.init(gpa, &.{"--bare"});
    defer hub.deinit(gpa);
    var a = try Repo.init(gpa, &.{});
    defer a.deinit(gpa);
    try a.addOrigin(gpa, &hub);
    // Would hold back the sessions' answers.
    try a.env.put("GIT_FLUSH", "0");

    var ga = try a.open(gpa);
    defer ga.close();
    ga.timeouts.request = .fromSeconds(5);
    const one = "refs/issues/a7f3b2c1-4e5d-4a8b-9c1e-2f3a4b5c6d7e";
    const two = "refs/issues/b8e4c3d2-5f6e-4b9c-8d2f-3a4b5c6d7e8f";
    const root = try ga.writeObject(.commit, try commitBytes(arena, .sha1, &.{}, "root\n"));
    try testing.expect(ga.hash_objects[@backingInt(object.ObjectKind.commit)] != null);

    const hooks = try std.fmt.allocPrint(arena, "{s}/.git/hooks", .{a.path});
    const rt = try std.fmt.allocPrint(arena, "{s}/reference-transaction", .{hooks});
    const pp = try std.fmt.allocPrint(arena, "{s}/pre-push", .{hooks});
    // Long enough for git to reach its hook on a loaded machine.
    const short: GitProcess.Timeouts = .{
        .command = .fromSeconds(1),
        .network = .fromSeconds(1),
    };
    const started = std.Io.Clock.awake.now(io);

    // update-ref, with its input on stdin, waits on its hook before the
    // refs move...
    try writeHook(gpa, &a.env, rt, "#!/bin/sh\nexec sleep 10\n");
    ga.timeouts = short;
    try testing.expectError(
        error.GitTimedOut,
        ga.updateRefs(&.{.{ .name = one, .op = .{ .create = root } }}),
    );
    ga.timeouts = .{};
    try testing.expect(try ga.resolveRef(one) == null);

    // ...or after: then the update is done.
    try writeHook(gpa, &a.env, rt, "#!/bin/sh\ntest \"$1\" = committed && exec sleep 10\nexit 0\n");
    ga.timeouts = short;
    try ga.updateRefs(&.{.{ .name = one, .op = .{ .create = root } }});
    ga.timeouts = .{};
    try testing.expect((try ga.resolveRef(one)).?.eql(root));
    try std.Io.Dir.cwd().deleteFile(io, rt);
    try ga.updateRefs(&.{.{ .name = two, .op = .{ .create = root } }});

    // push, under the network limit.
    try writeHook(gpa, &a.env, pp, "#!/bin/sh\nexec sleep 10\n");
    ga.timeouts = short;
    try testing.expectError(
        error.GitTimedOut,
        ga.push(arena, "origin", &.{one ++ ":" ++ one}, .{ .atomic = true }),
    );
    // Each hook sleeps 10 s: none was waited out.
    const took = started.durationTo(std.Io.Clock.awake.now(io));
    try testing.expect(took.toSeconds() < 8);
}

fn writeHook(
    gpa: Allocator,
    env: *const std.process.Environ.Map,
    path: []const u8,
    script: []const u8,
) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = script });
    try runGit(gpa, env, ".", &.{ "chmod", "+x", path });
}

test "GitProcess.beginImport: SHA-1 and SHA-256 publish atomically and remove staging" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "--object-format=sha1", "--object-format=sha256" }) |format| {
        var fixture = try Repo.init(gpa, &.{ "--bare", format });
        defer fixture.deinit(gpa);
        var git = try fixture.open(gpa);
        defer git.close();
        const main = issuez.Repo(GitProcess).init(&git);
        var stage = try git.beginImport(arena);
        const path = try arena.dupe(u8, stage.path);
        {
            defer stage.deinit();
            const scratch = issuez.Repo(GitProcess).init(&stage.git);
            const made = try scratch.create(arena, .{ .title = "Staged" }, .{});
            try testing.expect((try main.find(arena, made.id)) == null);
            try testing.expectEqual(@as(usize, 1), try stage.commit(arena, &git));
            try testing.expectError(error.InvalidValue, stage.commit(arena, &git));
            const published = (try main.find(arena, made.id)).?;
            try testing.expectEqualStrings("Staged", published.title);
        }
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    }
}

test "GitProcess.open: past Apple's git stub, and only that" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var env = try repo.env.clone(gpa);
    defer env.deinit();

    try env.put("PATH", "/usr/bin:/bin");
    var stubbed = try GitProcess.open(io, gpa, .{ .path = repo.path, .environ_map = &env });
    defer stubbed.close();
    try testing.expect(std.mem.endsWith(u8, stubbed.git_exe, "/git"));
    try testing.expect(!std.mem.startsWith(u8, stubbed.git_exe, "/usr/bin/"));
    // It really is a git, for reads and the long-lived sessions alike.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const blob = try stubbed.writeObject(.blob, "hello\n");
    try testing.expect(try stubbed.readObject(arena_state.allocator(), blob) != null);

    // A git chosen some other way stays what it was.
    var named = try GitProcess.open(io, gpa, .{
        .path = repo.path,
        .environ_map = &env,
        .git = stubbed.git_exe,
    });
    defer named.close();
    try testing.expectEqualStrings(stubbed.git_exe, named.git_exe);
}

test "GitProcess.open: cancellation during opening is not retained" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{});
    defer repo.deinit(gpa);
    var flag: std.atomic.Value(bool) = .init(true);
    try testing.expectError(error.Canceled, GitProcess.open(io, gpa, .{
        .path = repo.path,
        .environ_map = &repo.env,
        .cancel = &flag,
    }));
    flag.store(false, .release);
    var git = try GitProcess.open(io, gpa, .{
        .path = repo.path,
        .environ_map = &repo.env,
        .cancel = &flag,
    });
    defer git.close();
    try testing.expect(git.cancel == null);
}

test "branches: names, HEAD, and fast-forwards that keep work, GitSim as git" {
    const gpa = testing.allocator;
    var repo = try Repo.init(gpa, &.{"--initial-branch=main"});
    defer repo.deinit(gpa);
    var git = try repo.open(gpa);
    defer git.close();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var world: GitSim.World = .{ .clones = &.{.{ .name = "a" }} };
    var sim = try GitSim.init(arena, &world, 0);

    const a = [_]CodeFile{.{ .path = "f", .data = "1\n" }};
    const b = [_]CodeFile{.{ .path = "f", .data = "2\n" }};
    const side = "refs/heads/feature/x";
    var tips: [3]Oid = undefined;
    inline for (.{ &git, &sim }) |s| {
        const one = try codeCommit(arena, s, &.{}, "one\n", &a);
        const two = try codeCommit(arena, s, &.{one}, "two\n", &b);
        const other = try codeCommit(arena, s, &.{one}, "other\n", &a);
        tips = .{ one, two, other };
        try s.updateRefs(&.{
            .{ .name = "refs/heads/main", .op = .{ .create = one } },
            .{ .name = side, .op = .{ .create = two } },
            .{ .name = "refs/tags/v1", .op = .{ .create = other } },
        });
        const hex = one.hex();
        for ([_]struct { []const u8, ?Oid }{
            .{ "main", one },             .{ "refs/heads/main", one },
            .{ "HEAD", one },             .{ "feature/x", two },
            .{ "v1", other },             .{ hex.slice(), one },
            .{ hex.slice()[0..12], one }, .{ "nope", null },
            .{ "", null },                .{ "a\nb", null },
        }) |c| {
            const got = try s.commitOf(arena, c[0]);
            try testing.expectEqual(c[1] == null, got == null);
            if (c[1]) |want| try testing.expect(got.?.eql(want));
        }
        try testing.expectEqualStrings("refs/heads/main", (try s.symbolicRef(arena, "HEAD")).?);
        try testing.expect(try s.symbolicRef(arena, "refs/remotes/origin/HEAD") == null);

        try testing.expectEqual(.absent, try s.fastForward(arena, "refs/heads/no", two));
        try testing.expectEqual(.diverged, try s.fastForward(arena, side, other));
        try testing.expectEqual(.current, try s.fastForward(arena, side, one));
        const three = try codeCommit(arena, s, &.{two}, "three\n", &a);
        try testing.expectEqual(.moved, try s.fastForward(arena, side, three));
        try testing.expect((try s.resolveRef(side)).?.eql(three));

        const main = "refs/heads/main";
        try testing.expectEqual(.absent, try s.deleteBranch(arena, "refs/heads/no", one));
        try testing.expectEqual(.moved, try s.deleteBranch(arena, side, two));
        try testing.expectEqual(.in_use, try s.deleteBranch(arena, main, one));
        try testing.expectEqual(.deleted, try s.deleteBranch(arena, side, three));
        try testing.expect(try s.resolveRef(side) == null);
        try testing.expect(try s.resolveRef(main) != null);
    }

    // main is checked out here: its files come along, and what isn't
    // committed stays, or keeps the branch where it is.
    try runGit(gpa, &repo.env, repo.path, &.{ "git", "reset", "-q", "--hard" });
    var dir = try std.Io.Dir.cwd().openDir(io, repo.path, .{});
    defer dir.close(io);
    try dir.writeFile(io, .{ .sub_path = "f", .data = "mine\n" });
    try testing.expectEqual(.in_use, try git.fastForward(arena, "refs/heads/main", tips[1]));
    try testing.expect((try git.resolveRef("refs/heads/main")).?.eql(tips[0]));
    try dir.writeFile(io, .{ .sub_path = "f", .data = "1\n" });
    try dir.writeFile(io, .{ .sub_path = "new", .data = "mine\n" });
    try testing.expectEqual(.moved, try git.fastForward(arena, "refs/heads/main", tips[1]));
    try testing.expectEqualStrings("2\n", try dir.readFileAlloc(io, "f", arena, .limited(64)));
    try testing.expectEqualStrings("mine\n", try dir.readFileAlloc(io, "new", arena, .limited(64)));

    // Into the work tree: a branch, a new one, or none; what isn't
    // committed is never lost.
    const main = "refs/heads/main";
    try git.updateRefs(&.{.{ .name = side, .op = .{ .create = tips[0] } }});
    try git.checkout(arena, .{ .branch = "feature/x" });
    try testing.expectEqualStrings(side, (try git.symbolicRef(arena, "HEAD")).?);
    try testing.expectEqualStrings("1\n", try dir.readFileAlloc(io, "f", arena, .limited(64)));
    try git.checkout(arena, .{ .create = .{ .name = "y", .at = tips[1] } });
    try testing.expectEqualStrings("refs/heads/y", (try git.symbolicRef(arena, "HEAD")).?);
    try testing.expectEqualStrings("2\n", try dir.readFileAlloc(io, "f", arena, .limited(64)));
    try dir.writeFile(io, .{ .sub_path = "f", .data = "mine\n" });
    try testing.expectError(error.GitFailed, git.checkout(arena, .{ .branch = "feature/x" }));
    try testing.expectError(error.GitFailed, git.checkout(arena, .{ .branch = "nope" }));
    try testing.expectEqualStrings("mine\n", try dir.readFileAlloc(io, "f", arena, .limited(64)));
    try dir.writeFile(io, .{ .sub_path = "f", .data = "2\n" });
    try git.checkout(arena, .{ .detached = tips[0] });
    try testing.expect(try git.symbolicRef(arena, "HEAD") == null);
    try testing.expect((try git.resolveRef(main)).?.eql(tips[1]));
}
