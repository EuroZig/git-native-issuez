//! `issuez-host setup`: prepares the data directory, and is safe to run
//! again (the container runs it on every start).
//!
//! 1. sshd's host keys in `ssh/`, made once, so the server keeps its
//!    identity over image upgrades.
//! 2. `hooks/pre-receive` and `hooks/post-receive`, links to this program,
//!    for `core.hooksPath`.
//! 3. `registry.git`, if missing: ID 1 with the admin's key and email, and
//!    a registry policy naming that admin. A new server needs both.
//! 4. Every repository under `repos/`: its `core.hooksPath`, a policy at
//!    `refs/meta/public-policy` if it has none (naming the registry's
//!    admins), and a ban on every author email of its issues and
//!    milestones that no ID has. Otherwise anyone could claim a
//!    maintainer's email with a first push and own their issues. An admin
//!    lifts the bans, or gives the emails to their owners' IDs. Then it
//!    numbers the issues that have no number (`numbers.zig`), if the
//!    repository has the counter. A repository without it can follow a
//!    forge's numbers, so setup only says how many issues have no number,
//!    and that `repo number <name>` gives them. Nothing with
//!    `ISSUEZ_HOST_NUMBERS=off`.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const GitProcess = issuez.backend.GitProcess;
const object = issuez.backend.object;
const Oid = object.Oid;
const context = @import("context.zig");
const Context = context.Context;
const layout_mod = @import("layout.zig");
const registry_mod = @import("registry.zig");
const registry_store = @import("registry_store.zig");
const policy_mod = @import("policy.zig");
const tree_file = @import("tree_file.zig");
const post_receive = @import("post_receive.zig");
const numbers = @import("numbers.zig");

pub const help =
    \\usage: issuez-host setup [--admin-email <email> --admin-key <public key>]
    \\
    \\Prepare the data directory: host keys, the hook, registry.git and the
    \\repositories under repos/. Safe to run again.
    \\
    \\A new server (no registry.git yet) needs its first admin: an email and
    \\a public key as in authorized_keys (`ssh-ed25519 AAAA... comment`). They
    \\may also come from ISSUEZ_ADMIN_EMAIL and ISSUEZ_ADMIN_KEY.
    \\
    \\In a repository that already has issues, every author email that no ID
    \\has is banned, so nobody can claim it with a first push. An admin
    \\lifts the bans as their owners register.
    \\
    \\Issues that have no number get one, as after a push, unless
    \\ISSUEZ_HOST_NUMBERS is off. A repository that the server never
    \\numbered gets none: setup lists it, and a registry admin numbers it
    \\with `ssh git@<host> repo number <name>`.
    \\
;

const host_key_types = [_][]const u8{ "ed25519", "ecdsa" };

/// The identity of sync's merges (format.md §4): nobody's email.
const merge_email = "git-issue@invalid";

const Admin = struct { email: []const u8, key_type: []const u8, key: []const u8, fp: []const u8 };

pub fn main(ctx: *Context, args: []const []const u8) u8 {
    const arena = ctx.arena;
    var email: ?[]const u8 = ctx.environ_map.get("ISSUEZ_ADMIN_EMAIL");
    var key_line: ?[]const u8 = ctx.environ_map.get("ISSUEZ_ADMIN_KEY");
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            ctx.out.writeAll(help) catch {};
            return context.exit_ok;
        }
        const is_email = std.mem.eql(u8, arg, "--admin-email");
        if (!is_email and !std.mem.eql(u8, arg, "--admin-key"))
            return ctx.fail("unknown option '{s}'. Run 'issuez-host setup --help'.", .{arg});
        i += 1;
        if (i == args.len) return ctx.fail("{s} needs a value", .{arg});
        if (is_email) email = args[i] else key_line = args[i];
    }
    if (email != null and email.?.len == 0) email = null;
    if (key_line != null and key_line.?.len == 0) key_line = null;
    if ((email == null) != (key_line == null))
        return ctx.fail("the admin needs both --admin-email and --admin-key", .{});
    const admin: ?Admin = if (email) |e| parseAdmin(arena, e, key_line.?) catch |err| switch (err) {
        error.OutOfMemory => return ctx.oom(),
        error.InvalidEmail => return ctx.fail("'{s}' is not an email", .{e}),
        error.InvalidKey => return ctx.fail(
            "--admin-key is a public key as in authorized_keys: <type> <base64> [comment]",
            .{},
        ),
    } else null;
    return run(ctx, admin) catch |e| switch (e) {
        error.OutOfMemory => ctx.oom(),
        error.Reported => context.exit_fatal,
    };
}

fn parseAdmin(arena: Allocator, email: []const u8, line: []const u8) !Admin {
    if (!registry_mod.validEmail(email)) return error.InvalidEmail;
    var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
    const key_type = words.next() orelse return error.InvalidKey;
    const key = words.next() orelse return error.InvalidKey;
    var buf: [50]u8 = undefined;
    const fp = registry_mod.fingerprintOf(key, &buf) orelse return error.InvalidKey;
    return .{
        .email = email,
        .key_type = key_type,
        .key = key,
        .fp = try arena.dupe(u8, fp),
    };
}

const Error = error{ OutOfMemory, Reported };

/// `fatal:` on stderr, and Reported.
fn fatal(ctx: *Context, comptime fmt: []const u8, args: anytype) error{Reported} {
    _ = ctx.fatal(fmt, args);
    return error.Reported;
}

fn run(ctx: *Context, admin: ?Admin) Error!u8 {
    const arena = ctx.arena;
    const numbering = numbers.enabled(ctx.environ_map) catch
        return fatal(ctx, "{s} is on or off", .{numbers.env});
    const l = ctx.layout;
    const cwd = std.Io.Dir.cwd();
    const repos = try l.repos(arena);
    const keys = try l.hostKeys(arena);
    const hooks = try l.hooks(arena);
    for ([_][]const u8{ repos, keys, hooks }) |dir| cwd.createDirPath(ctx.io, dir) catch |e|
        return fatal(ctx, "can't create {s}: {t}", .{ dir, e });
    const env = try registry_store.serverEnviron(arena, ctx.environ_map);

    // 1. Host keys.
    for (host_key_types) |t| {
        const path = try std.fmt.allocPrint(arena, "{s}/ssh_host_{s}_key", .{ keys, t });
        if (exists(ctx, path)) continue;
        try runTool(ctx, env, &.{ "ssh-keygen", "-q", "-t", t, "-N", "", "-C", "", "-f", path });
        say(ctx, "Made the host key {s}", .{path});
    }

    // 2. The hooks.
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_len = std.process.executablePath(ctx.io, &exe_buf) catch |e|
        return fatal(ctx, "can't find my own path: {t}", .{e});
    const exe = exe_buf[0..exe_len];
    for ([_][]const u8{ "pre-receive", "post-receive" }) |hook_name| {
        const link = try std.fmt.allocPrint(arena, "{s}/{s}", .{ hooks, hook_name });
        var link_buf: [std.fs.max_path_bytes]u8 = undefined;
        const current = if (cwd.readLink(ctx.io, link, &link_buf)) |n| link_buf[0..n] else |_| "";
        if (std.mem.eql(u8, current, exe)) continue;
        cwd.deleteFile(ctx.io, link) catch {};
        cwd.symLink(ctx.io, exe, link, .{}) catch |e|
            return fatal(ctx, "can't link {s}: {t}", .{ link, e });
        say(ctx, "Linked the hook {s} to {s}", .{ link, exe });
    }

    // 3. The registry.
    const lock_path = try l.registryLock(arena);
    const lock = registry_store.lock(ctx.io, lock_path) catch |e|
        return fatal(ctx, "can't lock {s}: {t}", .{ lock_path, e });
    defer lock.close(ctx.io);
    const reg_path = try l.registry(arena);
    if (!exists(ctx, reg_path)) {
        const a = admin orelse return fatal(
            ctx,
            "there is no {s} yet: a new server needs --admin-email and --admin-key",
            .{reg_path},
        );
        const init = [_][]const u8{
            "git", "init", "-q", "--bare", "--initial-branch=main", reg_path,
        };
        try runTool(ctx, env, &init);
        var git = try openGit(ctx, env, reg_path);
        defer git.close();
        const store = registry_store.Store(GitProcess).init(&git);
        var diag: registry_mod.Diagnostic = .{};
        var snap = store.load(arena, &diag) catch |e|
            return fatal(ctx, "can't read {s}: {t}", .{ reg_path, e });
        _ = snap.registry.createId(a.fp, a.email) catch |e|
            return fatal(ctx, "can't register the admin: {t}", .{e});
        const admins = [_]policy_mod.Admin{.{ .type = "mail", .value = a.email }};
        const policy_text = try policy_mod.initialText(arena, &admins);
        _ = store.commit(arena, snap, &.{
            .{ .name = registry_store.registry_file, .data = try snap.registry.writeAlloc(arena) },
            .{ .name = registry_store.policy_file, .data = policy_text },
        }, "Set up the registry") catch |e|
            return fatal(ctx, "can't write {s}: {t}", .{ reg_path, e });
        say(ctx, "Made {s}: ID 1 is the admin {s} ({s})", .{ reg_path, a.email, a.fp });
    } else if (admin != null) {
        say(ctx, "{s} exists: --admin-email and --admin-key change nothing", .{reg_path});
    }

    var git = try openGit(ctx, env, reg_path);
    defer git.close();
    const store = registry_store.Store(GitProcess).init(&git);
    var diag: registry_mod.Diagnostic = .{};
    var snap = store.load(arena, &diag) catch |e| switch (e) {
        error.InvalidRegistry => return fatal(
            ctx,
            "{s} is damaged (line {d}: {s})",
            .{ reg_path, diag.line, diag.message },
        ),
        else => return fatal(ctx, "can't read {s}: {t}", .{ reg_path, e }),
    };
    const reg_policy_text = store.readFile(arena, snap, registry_store.policy_file) catch |e|
        return fatal(ctx, "can't read the registry policy: {t}", .{e});
    const reg_policy = policy_mod.Policy.parse(arena, reg_policy_text orelse "", &diag) catch |e|
        switch (e) {
            error.InvalidPolicy => return fatal(
                ctx,
                "the registry policy is invalid (line {d}: {s})",
                .{ diag.line, diag.message },
            ),
            error.OutOfMemory => return error.OutOfMemory,
        };

    // 4. The repositories.
    var dir = cwd.openDir(ctx.io, repos, .{ .iterate = true }) catch |e|
        return fatal(ctx, "can't open {s}: {t}", .{ repos, e });
    defer dir.close(ctx.io);
    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (true) {
        const next = it.next(ctx.io) catch |e|
            return fatal(ctx, "can't list {s}: {t}", .{ repos, e });
        const entry = next orelse break;
        if (entry.kind == .directory and layout_mod.validRepoName(entry.name))
            try names.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);

    var banned: std.ArrayList([]const u8) = .empty;
    const Uncounted = struct { name: []const u8, issues: usize };
    var uncounted: std.ArrayList(Uncounted) = .empty;
    for (names.items) |name| {
        const path = (try l.repo(arena, name)).?;
        try runTool(ctx, env, &.{ "git", "-C", path, "config", "core.hooksPath", hooks });
        var repo_git = try openGit(ctx, env, path);
        defer repo_git.close();
        try writePolicy(ctx, &repo_git, name, reg_policy.admins);
        const authors = authorEmails(arena, &repo_git) catch |e|
            return fatal(ctx, "can't read the history of {s}: {t}", .{ name, e });
        for (authors) |a| {
            if (snap.registry.ownerOfEmail(a) != null) continue;
            snap.registry.giveEmail(.banned, a) catch |e| switch (e) {
                error.InvalidEmail => continue, // nobody can claim it anyway
                else => return fatal(ctx, "can't ban {s}: {t}", .{ a, e }),
            };
            try banned.append(arena, a);
        }
        // A problem here is a warning: the next push or setup tries again.
        if (numbering) {
            const result = post_receive.numberRepo(ctx, path, null, .counted) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Reported => continue,
            };
            if (result.uncounted > 0)
                try uncounted.append(arena, .{ .name = name, .issues = result.uncounted });
        }
    }
    for (uncounted.items) |u| say(
        ctx,
        "{s}: the server never numbered this repository, and {d} of its issues " ++
            "have no number. To number them: ssh git@<host> repo number {s}",
        .{ u.name, u.issues, u.name },
    );
    if (banned.items.len > 0) {
        const message = "Ban the unclaimed authors of the repositories";
        _ = store.saveRegistry(arena, snap, message) catch |e|
            return fatal(ctx, "can't write {s}: {t}", .{ reg_path, e });
        ctx.err.writeAll(
            \\warning: these authors' emails had no ID, so they are banned: nobody can
            \\warning: claim them with a first push. Lift a ban, or give the email to its
            \\warning: owner's ID, once you know whose key it is.
            \\
        ) catch {};
        for (banned.items) |a| ctx.err.print("warning:   {s}\n", .{a}) catch {};
    }
    say(ctx, "Ready: {d} repositories", .{names.items.len});
    return context.exit_ok;
}

/// A policy naming the registry's admins, unless the repository has one.
fn writePolicy(
    ctx: *Context,
    git: *GitProcess,
    name: []const u8,
    admins: []const policy_mod.Admin,
) Error!void {
    const tip = git.resolveRef(policy_mod.ref) catch |e|
        return fatal(ctx, "can't read {s} of {s}: {t}", .{ policy_mod.ref, name, e });
    if (tip != null) return;
    const text = try policy_mod.initialText(ctx.arena, admins);
    _ = registry_store.commitFiles(
        GitProcess,
        git,
        ctx.arena,
        policy_mod.ref,
        null,
        &.{},
        &.{.{ .name = policy_mod.file, .data = text }},
        "Set up the policy",
    ) catch |e| return fatal(ctx, "can't write the policy of {s}: {t}", .{ name, e });
    say(ctx, "Wrote the policy of {s}", .{name});
}

/// Every author email in the history of the issues and milestones, each
/// once (ignoring case), without sync's merge identity and the server's
/// own (its number commits).
fn authorEmails(arena: Allocator, git: *GitProcess) ![]const []const u8 {
    const format = git.objectFormat();
    var seen: std.AutoHashMapUnmanaged([Oid.max_byte_len]u8, void) = .empty;
    var queue: std.ArrayList(Oid) = .empty;
    for ([_][]const u8{ "refs/issues/", "refs/milestones/" }) |prefix| {
        for (try git.listRefs(arena, prefix)) |r| try queue.append(arena, r.oid);
    }
    var out: std.ArrayList([]const u8) = .empty;
    while (queue.pop()) |oid| {
        const gop = try seen.getOrPut(arena, oid.bytes);
        if (gop.found_existing) continue;
        const obj = try git.readObject(arena, oid) orelse continue;
        if (obj.kind != .commit) continue;
        const c = object.Commit.parse(arena, format, obj.data) catch continue;
        try queue.appendSlice(arena, c.parents);
        const email = c.author.email;
        if (std.ascii.eqlIgnoreCase(email, merge_email)) continue;
        if (std.ascii.eqlIgnoreCase(email, registry_store.server_email)) continue;
        for (out.items) |e| {
            if (std.ascii.eqlIgnoreCase(e, email)) break;
        } else try out.append(arena, email);
    }
    return out.items;
}

fn openGit(ctx: *Context, env: *const std.process.Environ.Map, path: []const u8) Error!GitProcess {
    return GitProcess.open(ctx.io, ctx.gpa, .{ .path = path, .environ_map = env }) catch |e|
        fatal(ctx, "can't open {s}: {t}", .{ path, e });
}

fn runTool(
    ctx: *Context,
    env: *const std.process.Environ.Map,
    argv: []const []const u8,
) Error!void {
    const options: std.process.RunOptions = .{ .argv = argv, .environ_map = env };
    const result = std.process.run(ctx.arena, ctx.io, options) catch |e|
        return fatal(ctx, "can't run {s}: {t}", .{ argv[0], e });
    const ok = result.term == .exited and result.term.exited == 0;
    if (!ok) return fatal(ctx, "{s} failed: {s}", .{ argv[0], result.stderr });
}

fn exists(ctx: *Context, path: []const u8) bool {
    std.Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
    return true;
}

fn say(ctx: *Context, comptime fmt: []const u8, args: anytype) void {
    ctx.out.print(fmt ++ "\n", args) catch {};
}

const testing = std.testing;

test parseAdmin {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try parseAdmin(
        arena,
        "carol@example.org",
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC5S7VLGxBa94NJU+CZCwjgXs/jUKxruM8HuREZ6SI2H carol\n",
    );
    try testing.expectEqualStrings("SHA256:MNbl9IHFNMvUvOn80iFI+nX2hIdzye1sJTvPphRiy8k", a.fp);
    try testing.expectEqualStrings("ssh-ed25519", a.key_type);
    try testing.expectError(error.InvalidEmail, parseAdmin(arena, "carol", "ssh-ed25519 AAAA"));
    try testing.expectError(error.InvalidKey, parseAdmin(arena, "c@x.org", "ssh-ed25519"));
    try testing.expectError(error.InvalidKey, parseAdmin(arena, "c@x.org", "ssh-ed25519 !!"));
}
