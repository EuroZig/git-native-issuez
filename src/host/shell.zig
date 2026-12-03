//! `issuez-host shell <fingerprint>`: sshd's forced command for one key
//! (`keys_command.zig` writes it). The command the client asked for is in
//! `SSH_ORIGINAL_COMMAND`. Allowed:
//!
//! - `git-upload-pack '<name>.git'` (a fetch or clone): any key that isn't
//!   banned;
//! - `git-receive-pack '<name>.git'` (a push): any key that isn't banned;
//!   the pre-receive hook decides, from `ISSUEZ_KEY`;
//! - the management commands (`help`, `whoami`, `keys`, `emails`, `repo`);
//! - nothing: the TUI.
//!
//! A repository that doesn't exist and one the key can't use get the same
//! message, so nobody learns which names exist.

const std = @import("std");
const Allocator = std.mem.Allocator;
const context = @import("context.zig");
const Context = context.Context;
const registry_mod = @import("registry.zig");
const registry_store = @import("registry_store.zig");
const layout_mod = @import("layout.zig");
const manage = @import("manage.zig");
const admin = @import("admin.zig");
const repos = @import("repos.zig");
const policy_mod = @import("policy.zig");

/// The environment variable the hook reads the pusher's key from.
pub const key_env = "ISSUEZ_KEY";

pub const help =
    \\usage: issuez-host shell <fingerprint>
    \\
    \\sshd's forced command for one key: runs what SSH_ORIGINAL_COMMAND asks
    \\for, if it is allowed.
    \\
;

/// What `ssh git@<host> help` prints.
pub const user_help =
    \\Commands, as `ssh git@<host> <command>`:
    \\   help      Show this help
    \\   whoami    Show your ID, keys and emails
    \\   keys      List, add or remove your SSH keys
    \\   emails    List, add or remove your git emails
    \\   admin     Bans, wildcards and emails of others (registry admins)
    \\   repo      List or delete repositories (registry admins)
    \\
    \\Clone with `git clone git@<host>:<name>.git`. Anyone may read. Your
    \\first push registers your key, with the one email your commits use.
    \\
;

pub const Request = union(enum) {
    /// No command: an interactive session.
    interactive,
    upload_pack: []const u8,
    receive_pack: []const u8,
    /// `help`, `whoami`, `keys`, `emails`, `repo`, with their arguments.
    manage: []const []const u8,
};

const management = [_][]const u8{ "help", "whoami", "keys", "emails", "admin", "repo" };

pub const ParseError = error{ NotAllowed, BadPath } || Allocator.Error;

/// What the client asked for. The repository path is as written, minus
/// its quotes and a leading `/` or `~/`.
pub fn parseRequest(arena: Allocator, command: ?[]const u8) ParseError!Request {
    const cmd = std.mem.trim(u8, command orelse return .interactive, " \t");
    if (cmd.len == 0) return .interactive;
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, cmd, " \t");
    while (it.next()) |w| try words.append(arena, w);
    const first = words.items[0];

    for (management) |m| if (std.mem.eql(u8, first, m)) return .{ .manage = words.items };

    // `git-upload-pack 'x.git'`, or `git upload-pack 'x.git'`.
    var verb = first;
    var rest = std.mem.trimStart(u8, cmd[first.len..], " \t");
    if (std.mem.eql(u8, first, "git") and words.items.len > 1) {
        verb = try std.fmt.allocPrint(arena, "git-{s}", .{words.items[1]});
        rest = std.mem.trimStart(u8, rest[words.items[1].len..], " \t");
    }
    const upload = std.mem.eql(u8, verb, "git-upload-pack");
    if (!upload and !std.mem.eql(u8, verb, "git-receive-pack")) return error.NotAllowed;
    const path = try repoPath(rest);
    return if (upload) .{ .upload_pack = path } else .{ .receive_pack = path };
}

/// One argument, in single quotes or bare, with no quotes inside.
fn repoPath(arg: []const u8) error{BadPath}![]const u8 {
    var p = std.mem.trim(u8, arg, " \t");
    if (p.len >= 2 and p[0] == '\'' and p[p.len - 1] == '\'') p = p[1 .. p.len - 1];
    if (p.len == 0) return error.BadPath;
    for (p) |c| if (c == '\'' or c == '"' or c == '\\' or c == ' ' or c == '\t')
        return error.BadPath;
    if (std.mem.startsWith(u8, p, "~/")) p = p[2..];
    if (std.mem.startsWith(u8, p, "/")) p = p[1..];
    return p;
}

/// What the shell does about a request.
pub const Plan = union(enum) {
    /// Replace this process with it.
    exec: struct { argv: []const []const u8, set_key: bool },
    /// Print it to stdout and end.
    print: []const u8,
    /// Say why on stderr and fail.
    refuse: []const u8,
    /// A management command on the registry (`manage.zig`).
    manage: []const []const u8,
    /// `repo ...` (`repos.zig`).
    repo: []const []const u8,
    /// Push-to-create: make the repository, then receive the push.
    create: []const u8,
};

/// `is_admin`: the key is a registry admin's.
pub fn plan(
    ctx: *Context,
    request: Request,
    key_id: registry_mod.Id,
    is_admin: bool,
) Allocator.Error!Plan {
    if (key_id == .banned) return .{ .refuse = "this key is banned" };
    switch (request) {
        .interactive => return .{
            .refuse = "there is no interactive session yet. Run 'ssh git@<host> help'.",
        },
        .manage => |words| {
            if (std.mem.eql(u8, words[0], "help")) return .{ .print = user_help };
            if (std.mem.eql(u8, words[0], "repo")) return .{ .repo = words };
            for (manage.commands) |c| if (std.mem.eql(u8, words[0], c)) return .{ .manage = words };
            return .{ .refuse = try std.fmt.allocPrint(
                ctx.arena,
                "'{s}' is not built yet in this version of issuez-host",
                .{words[0]},
            ) };
        },
        .upload_pack, .receive_pack => |typed| {
            const upload = request == .upload_pack;
            const name = try layout_mod.fullRepoName(ctx.arena, typed);
            const path = try ctx.layout.repo(ctx.arena, name) orelse return notFound(ctx, name);
            std.Io.Dir.cwd().access(ctx.io, path, .{}) catch {
                // Only registry admins learn that a name is free.
                if (!upload and is_admin) return .{ .create = name };
                return notFound(ctx, name);
            };
            const argv = try ctx.arena.dupe([]const u8, &.{
                "git",
                if (upload) "upload-pack" else "receive-pack",
                path,
            });
            return .{ .exec = .{ .argv = argv, .set_key = !upload } };
        },
    }
}

fn notFound(ctx: *Context, name: []const u8) Allocator.Error!Plan {
    return .{ .refuse = try std.fmt.allocPrint(
        ctx.arena,
        "repository '{s}' not found",
        .{name},
    ) };
}

pub fn main(ctx: *Context, args: []const []const u8) u8 {
    if (args.len == 1 and (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help"))) {
        ctx.out.writeAll(help) catch {};
        return context.exit_ok;
    }
    if (args.len != 1) return ctx.fail("shell takes <fingerprint>", .{});
    const fingerprint = args[0];
    if (!registry_mod.validFingerprint(fingerprint))
        return ctx.fail("not a key fingerprint: '{s}'", .{fingerprint});

    const request = parseRequest(ctx.arena, ctx.environ_map.get("SSH_ORIGINAL_COMMAND")) catch |e|
        switch (e) {
            error.OutOfMemory => return ctx.oom(),
            error.NotAllowed => return ctx.fail(
                "that command is not allowed here. Run 'ssh git@<host> help'.",
                .{},
            ),
            error.BadPath => return ctx.fail("not a repository name", .{}),
        };

    const registry_path = ctx.layout.registry(ctx.arena) catch return ctx.oom();
    var diag: registry_mod.Diagnostic = .{};
    const registry = registry_store.loadFromDisk(
        ctx.io,
        ctx.gpa,
        ctx.arena,
        ctx.environ_map,
        registry_path,
        &diag,
    ) catch |e| switch (e) {
        error.InvalidRegistry => return ctx.fatal(
            "the server's registry is damaged (line {d}: {s})",
            .{ diag.line, diag.message },
        ),
        else => return ctx.fatal("can't read the server's registry: {t}", .{e}),
    };
    const key_id: registry_mod.Id = if (registry) |r|
        r.registry.idOfKey(fingerprint)
    else
        .anonymous;
    const is_admin = if (registry) |r| blk: {
        const policy = policy_mod.Policy.parse(ctx.arena, r.policy orelse "", &diag) catch |e|
            switch (e) {
                error.OutOfMemory => return ctx.oom(),
                error.InvalidPolicy => return ctx.fatal(
                    "the registry policy is invalid (line {d}: {s})",
                    .{ diag.line, diag.message },
                ),
            };
        break :blk admin.isRegistryAdmin(ctx.arena, &r.registry, policy, fingerprint) catch
            return ctx.oom();
    } else false;

    const p = plan(ctx, request, key_id, is_admin) catch return ctx.oom();
    switch (p) {
        .print => |text| {
            ctx.out.writeAll(text) catch return context.exit_error;
            return context.exit_ok;
        },
        .refuse => |why| {
            const code = ctx.fail("{s}", .{why});
            // A refused push: for an admin with the wrong key, push-to-create.
            if (key_id == .anonymous and request == .receive_pack) ctx.noIdHint();
            return code;
        },
        .manage => |words| {
            const code = manage.main(ctx, fingerprint, words);
            const admin_command = std.mem.eql(u8, words[0], "admin");
            if (code != context.exit_ok and admin_command and key_id == .anonymous)
                ctx.noIdHint();
            return code;
        },
        .repo => |words| {
            const code = repos.main(ctx, is_admin, words);
            if (code != context.exit_ok and key_id == .anonymous) ctx.noIdHint();
            return code;
        },
        .create => |name| {
            const path = repos.create(ctx, name, fingerprint, &registry.?.registry) catch |e|
                switch (e) {
                    error.OutOfMemory => return ctx.oom(),
                    error.Reported => return context.exit_fatal,
                };
            const argv = ctx.arena.dupe([]const u8, &.{ "git", "receive-pack", path }) catch
                return ctx.oom();
            return execGit(ctx, fingerprint, argv, true);
        },
        .exec => |e| return execGit(ctx, fingerprint, e.argv, e.set_key),
    }
}

/// Replaces this process with git. For a push, the hook learns the key and
/// the data directory from the environment: sshd's is bare.
fn execGit(ctx: *Context, fingerprint: []const u8, argv: []const []const u8, set_key: bool) u8 {
    if (set_key) {
        ctx.environ_map.put(key_env, fingerprint) catch return ctx.oom();
        ctx.environ_map.put(layout_mod.env_root, ctx.layout.root) catch return ctx.oom();
    }
    ctx.out.flush() catch {};
    ctx.err.flush() catch {};
    const err = std.process.replace(ctx.io, .{ .argv = argv, .environ_map = ctx.environ_map });
    return ctx.fatal("can't run git: {t}", .{err});
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

test parseRequest {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try parseRequest(arena, null) == .interactive);
    try testing.expect(try parseRequest(arena, "  ") == .interactive);

    const cases = [_]struct { []const u8, []const u8, bool }{
        .{ "git-upload-pack 'project.git'", "project.git", true },
        .{ "git-upload-pack '/project.git'", "project.git", true },
        .{ "git-upload-pack '~/project.git'", "project.git", true },
        .{ "git upload-pack 'project.git'", "project.git", true },
        .{ "git-receive-pack 'project.git'", "project.git", false },
        .{ "git-receive-pack project.git", "project.git", false },
    };
    for (cases) |c| {
        const r = try parseRequest(arena, c[0]);
        if (c[2]) {
            try testing.expectEqualStrings(c[1], r.upload_pack);
        } else {
            try testing.expectEqualStrings(c[1], r.receive_pack);
        }
    }

    const m = try parseRequest(arena, "emails add a@x.org");
    try testing.expectEqual(3, m.manage.len);
    try testing.expectEqualStrings("add", m.manage[1]);

    try testing.expectError(error.NotAllowed, parseRequest(arena, "git-upload-archive 'p.git'"));
    try testing.expectError(error.NotAllowed, parseRequest(arena, "sh -c 'id'"));
    try testing.expectError(error.NotAllowed, parseRequest(arena, "bash"));
    try testing.expectError(error.BadPath, parseRequest(arena, "git-upload-pack"));
    try testing.expectError(error.BadPath, parseRequest(arena, "git-upload-pack 'a b.git'"));
    try testing.expectError(error.BadPath, parseRequest(arena, "git-upload-pack 'a'; id'"));
}

test plan {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "repos/project.git");
    const root = try std.fmt.allocPrint(arena, ".zig-cache/tmp/{s}", .{tmp.sub_path});

    var out: std.Io.Writer.Allocating = .init(arena);
    var env: std.process.Environ.Map = .init(arena);
    var ctx: Context = .{
        .io = testing.io,
        .gpa = arena,
        .arena = arena,
        .out = &out.writer,
        .err = &out.writer,
        .environ_map = &env,
        .layout = .{ .root = root },
    };
    const user: registry_mod.Id = .{ .number = 1 };

    const fetch = try plan(&ctx, .{ .upload_pack = "project.git" }, .anonymous, false);
    try testing.expectEqualStrings("upload-pack", fetch.exec.argv[1]);
    try testing.expect(std.mem.endsWith(u8, fetch.exec.argv[2], "/repos/project.git"));
    try testing.expect(!fetch.exec.set_key);

    const push = try plan(&ctx, .{ .receive_pack = "project.git" }, user, false);
    try testing.expectEqualStrings("receive-pack", push.exec.argv[1]);
    try testing.expect(push.exec.set_key);

    // `.git` is optional.
    const bare = try plan(&ctx, .{ .upload_pack = "project" }, .anonymous, false);
    try testing.expect(std.mem.endsWith(u8, bare.exec.argv[2], "/repos/project.git"));
    const new = try plan(&ctx, .{ .receive_pack = "new" }, user, true);
    try testing.expectEqualStrings("new.git", new.create);

    // Missing and invalid names read alike.
    const missing = try plan(&ctx, .{ .upload_pack = "nope.git" }, user, false);
    try testing.expectEqualStrings("repository 'nope.git' not found", missing.refuse);
    const outside = try plan(&ctx, .{ .upload_pack = "../registry.git" }, user, false);
    try testing.expectEqualStrings("repository '../registry.git' not found", outside.refuse);

    const banned = try plan(&ctx, .{ .upload_pack = "project.git" }, .banned, false);
    try testing.expectEqualStrings("this key is banned", banned.refuse);

    const words = [_][]const u8{"help"};
    const shown = try plan(&ctx, .{ .manage = &words }, user, false);
    try testing.expectEqualStrings(user_help, shown.print);
    try testing.expect(try plan(&ctx, .interactive, user, false) == .refuse);
    // Push-to-create: a registry admin's push to a free name; others,
    // and fetches, learn nothing.
    const create = try plan(&ctx, .{ .receive_pack = "new.git" }, user, true);
    try testing.expectEqualStrings("new.git", create.create);
    try testing.expect(try plan(&ctx, .{ .receive_pack = "new.git" }, user, false) == .refuse);
    try testing.expect(try plan(&ctx, .{ .upload_pack = "new.git" }, user, true) == .refuse);
    try testing.expect(try plan(&ctx, .{ .receive_pack = "../x.git" }, user, true) == .refuse);
    const whoami = [_][]const u8{"whoami"};
    try testing.expect(try plan(&ctx, .{ .manage = &whoami }, .anonymous, false) == .manage);
    const repo = [_][]const u8{ "repo", "list" };
    try testing.expect(try plan(&ctx, .{ .manage = &repo }, user, false) == .repo);
}
