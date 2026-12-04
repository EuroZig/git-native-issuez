//! `issuez-host pre-receive`: git's pre-receive hook for a served
//! repository (a link named `pre-receive` in `core.hooksPath` runs it).
//! The shell gives it the pusher's key in `ISSUEZ_KEY`.
//!
//! 1. Lock the registry.
//! 2. Find the key's ID. A banned key is refused.
//! 3. Read the push (a first pass of the format check) for the author
//!    emails of its new commits.
//! 4. A key no ID has: the push must carry exactly one email, unclaimed
//!    and not banned, and the policy must let anonymous users register.
//!    A new ID gets the key and that email.
//!    A key with an ID: every author email must be the ID's, unless the
//!    policy names the key or one of the ID's emails in a `relay` line. A
//!    push never adds an email to an ID that exists; `ssh git@<host>
//!    emails add` does. The role and the relay test come from the key and
//!    the ID's emails only: a foreign email in the push counts for neither.
//! 5. The format check, with enforced authors, or none for a relayer
//!    (format.md §11).
//! 6. The policy, commit by commit, for the pusher's role (`evaluator.zig`).
//! 7. If all of it passes and step 4 made an ID, commit it to the
//!    registry. After a relayer's push, ban the foreign emails that no ID
//!    has, as after an import. The lock goes when the process ends.
//!
//! If git then fails to move the refs, the new ID stays: it is valid.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const GitProcess = issuez.backend.GitProcess;
const object = issuez.backend.object;
const Oid = object.Oid;
const push_check = issuez.push_check;
const context = @import("context.zig");
const Context = context.Context;
const registry_mod = @import("registry.zig");
const registry_store = @import("registry_store.zig");
const policy_mod = @import("policy.zig");
const evaluator = @import("evaluator.zig");
const shell = @import("shell.zig");
const admin = @import("admin.zig");
const repos = @import("repos.zig");
const tree_file = @import("tree_file.zig");
const lfs_transfer = @import("lfs_transfer.zig");
const numbers = @import("numbers.zig");
const attachment_fmt = issuez.format.attachment;

pub const help =
    \\usage: issuez-host pre-receive
    \\
    \\git's pre-receive hook for a served repository. Reads `<old> <new> <ref>`
    \\lines from stdin and the pusher's key from ISSUEZ_KEY, registers a new
    \\key, and applies the registry, the format check and the policy.
    \\
;

/// What sync's merges are written by (format.md §4).
const merge_email = "git-issue@invalid";

const max_input = 16 << 20;

pub fn main(ctx: *Context, args: []const []const u8) u8 {
    if (args.len > 0) {
        if (std.mem.eql(u8, args[0], "-h") or std.mem.eql(u8, args[0], "--help")) {
            ctx.out.writeAll(help) catch {};
            return context.exit_ok;
        }
        return ctx.fail("pre-receive takes no arguments", .{});
    }
    const fingerprint = ctx.environ_map.get(shell.key_env) orelse
        return ctx.fail("pushes go through ssh: this one has no key", .{});
    if (!registry_mod.validFingerprint(fingerprint))
        return ctx.fail("{s} is not a key fingerprint", .{shell.key_env});
    const input = std.Io.Dir.cwd().readFileAlloc(
        ctx.io,
        "/dev/stdin",
        ctx.arena,
        .limited(max_input),
    ) catch |e| return ctx.fatal("can't read the hook's input: {t}", .{e});
    return run(ctx, fingerprint, input);
}

pub fn run(ctx: *Context, fingerprint: []const u8, input: []const u8) u8 {
    const arena = ctx.arena;
    // git runs the hook in the repository, with the push's quarantine in
    // the environment.
    var served = GitProcess.open(ctx.io, ctx.gpa, .{
        .path = ".",
        .environ_map = ctx.environ_map,
    }) catch |e| return ctx.fatal("can't open the repository: {t}", .{e});
    defer served.close();
    const updates = parseUpdates(arena, served.objectFormat(), input) catch |e| switch (e) {
        error.OutOfMemory => return ctx.oom(),
        error.BadLine => return ctx.fatal("the hook's input is not <old> <new> <ref> lines", .{}),
    };

    // The registry is another repository: none of this push's git
    // environment may reach it.
    const reg_env = registry_store.serverEnviron(arena, ctx.environ_map) catch return ctx.oom();
    const lock_path = ctx.layout.registryLock(arena) catch return ctx.oom();
    const lock = registry_store.lock(ctx.io, lock_path) catch |e|
        return ctx.fatal("can't lock {s}: {t}", .{ lock_path, e });
    defer lock.close(ctx.io);
    const reg_path = ctx.layout.registry(arena) catch return ctx.oom();
    var reg_git = GitProcess.open(ctx.io, ctx.gpa, .{
        .path = reg_path,
        .environ_map = reg_env,
    }) catch |e| switch (e) {
        error.NotARepository => return ctx.fatal("the server isn't set up: no {s}", .{reg_path}),
        else => return ctx.fatal("can't open {s}: {t}", .{ reg_path, e }),
    };
    defer reg_git.close();
    const store = registry_store.Store(GitProcess).init(&reg_git);
    var diag: registry_mod.Diagnostic = .{};
    var snap = store.load(arena, &diag) catch |e| switch (e) {
        error.InvalidRegistry => return ctx.fatal(
            "the server's registry is damaged (line {d}: {s})",
            .{ diag.line, diag.message },
        ),
        else => return ctx.fatal("can't read the server's registry: {t}", .{e}),
    };
    const policy = policy_mod.load(GitProcess, &served, arena, &diag) catch |e| switch (e) {
        error.InvalidPolicy => return ctx.fatal(
            "{s} is invalid (line {d}: {s})",
            .{ policy_mod.ref, diag.line, diag.message },
        ),
        else => return ctx.fatal("can't read {s}: {t}", .{ policy_mod.ref, e }),
    };

    var id = snap.registry.idOfKey(fingerprint);
    if (id == .banned) return ctx.fail("this key is banned", .{});

    // A first pass for the authors: format problems come in the second.
    const check = issuez.PushCheck(GitProcess).init(&served);
    const first_policy: push_check.Policy = .{ .allow_numbers = true, .allow_purge = true };
    const first = check.check(arena, updates, first_policy) catch |e|
        return ctx.fatal("can't read the push: {t}", .{e});
    const emails = authorEmails(arena, first) catch return ctx.oom();

    const marked = std.Io.Dir.cwd().access(ctx.io, repos.import_mark, .{});
    const new_repo = if (marked) true else |_| false;
    if (new_repo)
        return importPush(ctx, &served, &store, &snap, fingerprint, updates, first, emails);

    var created = false;
    if (id == .anonymous) {
        if (!policy.allows(.anonymous, .register, false)) {
            const code = ctx.fail("this server doesn't take new users", .{});
            ctx.noIdHint();
            return code;
        }
        if (emails.len == 0) return ctx.fail(
            "a first push registers your key with the email of your commits, " ++
                "and this push has no issue commits",
            .{},
        );
        if (emails.len > 1) {
            const list = std.mem.join(arena, ", ", emails) catch return ctx.oom();
            return ctx.fail(
                "a first push registers one email, and this push has commits by {s}. " ++
                    "Push the commits of one of them first.",
                .{list},
            );
        }
        id = snap.registry.createId(fingerprint, emails[0]) catch |e| return switch (e) {
            // Likely the user's own, under another of their keys.
            error.EmailTaken => blk: {
                const code = ctx.fail("{s} belongs to another user", .{emails[0]});
                ctx.noIdHint();
                break :blk code;
            },
            error.EmailBanned => ctx.fail("{s} is banned", .{emails[0]}),
            error.InvalidEmail => ctx.fail("'{s}' is not an email this server takes", .{emails[0]}),
            error.OutOfMemory => ctx.oom(),
            else => ctx.fatal("can't register the key: {t}", .{e}),
        };
        created = true;
    }

    // The ID's emails, and the push's that are its own (one of its
    // wildcards may give them). The others are foreign: they never make
    // the pusher an admin or a relayer.
    var pusher_emails: std.ArrayList([]const u8) = .empty;
    var foreign: std.ArrayList([]const u8) = .empty;
    const listed = snap.registry.emailsOf(arena, id) catch return ctx.oom();
    for (listed) |e| if (e.isExactMail() and !snap.registry.isDormant(e))
        pusher_emails.append(arena, e.value) catch return ctx.oom();
    for (emails) |email| {
        const own = snap.registry.emailBelongsTo(email, id);
        (if (own) &pusher_emails else &foreign).append(arena, email) catch return ctx.oom();
    }
    const role: policy_mod.Role = if (policy.isAdmin(fingerprint, pusher_emails.items))
        .admin
    else
        .user;
    // A new ID has only its one email, and a first push never relays.
    const relayer = !created and policy.isRelayer(fingerprint, pusher_emails.items);
    if (!relayer) for (foreign.items) |email| {
        const owner = snap.registry.ownerOfEmail(email);
        if (owner != null and owner.?.id == .banned) return ctx.fail("{s} is banned", .{email});
        if (owner != null) return ctx.fail("{s} belongs to another user", .{email});
        return ctx.fail(
            "{s} isn't one of your emails. Add it with: ssh git@<host> emails add {s}",
            .{ email, email },
        );
    };

    const check_policy = evaluator.pushCheckPolicy(policy, role, pusher_emails.items, relayer);
    const verdicts = check.check(arena, updates, check_policy) catch |e|
        return ctx.fatal("can't check the push: {t}", .{e});
    var refused = printProblems(ctx, verdicts, relayer);
    const pusher: evaluator.Pusher = .{ .role = role, .id = id, .registry = &snap.registry };
    const denials = evaluator.evaluate(
        GitProcess,
        &served,
        arena,
        policy,
        pusher,
        verdicts,
    ) catch |e| return ctx.fatal("can't apply the policy: {t}", .{e});
    for (denials) |d| {
        const hex = if (d.commit) |c| c.hex() else null;
        ctx.err.print("error: {s}: {s}{s}{s}\n", .{
            d.ref,
            d.message,
            if (hex != null) " in " else "",
            if (hex) |h| h.slice()[0..12] else "",
        }) catch {};
        refused = true;
    }
    if (missingBytes(ctx, verdicts)) refused = true;
    if (refused) return ctx.fail("push refused", .{});
    // Who may push the policy came first; now what it says must parse, or
    // it would refuse every later push.
    if (checkPushedPolicy(ctx, &served, updates)) |code| return code;
    if (relayer) {
        const why = "Ban the unclaimed authors of a relayed push";
        if (banUnclaimed(ctx, &store, &snap, foreign.items, why)) |code| return code;
    }
    return finish(ctx, &store, &snap, created, id, fingerprint, emails);
}

/// The first push into a repository push-to-create made: a registry
/// admin's, checked for the format only (its history has many authors),
/// whose unclaimed authors get banned, as setup does. If none of its
/// issues has a number, it starts the counter, so the server numbers them
/// (post-receive). Numbers that are there can be a forge's: then the
/// server gives none until `repo number`.
fn importPush(
    ctx: *Context,
    served: *GitProcess,
    store: *const registry_store.Store(GitProcess),
    snap: *registry_store.Store(GitProcess).Snapshot,
    fingerprint: []const u8,
    updates: []const push_check.Update,
    verdicts: []const push_check.Verdict,
    emails: []const []const u8,
) u8 {
    const arena = ctx.arena;
    var diag: registry_mod.Diagnostic = .{};
    const policy_text = store.readFile(arena, snap.*, registry_store.policy_file) catch |e|
        return ctx.fatal("can't read the registry policy: {t}", .{e});
    const reg_policy = policy_mod.Policy.parse(arena, policy_text orelse "", &diag) catch |e|
        return ctx.fatal("the registry policy is invalid: {t} (line {d}: {s})", .{
            e, diag.line, diag.message,
        });
    const is_admin = admin.isRegistryAdmin(arena, &snap.registry, reg_policy, fingerprint) catch
        return ctx.oom();
    if (!is_admin) return ctx.fail("only a registry admin may import into a new repository", .{});
    if (printProblems(ctx, verdicts, false) or missingBytes(ctx, verdicts))
        return ctx.fail("push refused", .{});
    if (checkPushedPolicy(ctx, served, updates)) |code| return code;
    const why = "Ban the unclaimed authors of an import";
    if (banUnclaimed(ctx, store, snap, emails, why)) |code| return code;
    const numbered = for (verdicts) |v| {
        const issue = v.issue orelse continue;
        if (issue.number != null) break true;
    } else false;
    if (!numbered) numbers.Numberer(GitProcess).init(served).startCounter(arena) catch |e|
        return ctx.fatal("can't start the numbers: {t}", .{e});
    std.Io.Dir.cwd().deleteFile(ctx.io, repos.import_mark) catch |e|
        return ctx.fatal("can't clear the import mark: {t}", .{e});
    ctx.err.writeAll("Imported. From now on, pushes here are checked as usual.\n") catch {};
    if (numbered) ctx.err.writeAll(
        \\Its issues have numbers already, so the server gives no new ones. To
        \\have it number new issues: ssh git@<host> repo number <name>
        \\
    ) catch {};
    return context.exit_ok;
}

/// Prints each attachment that a new commit adds and whose bytes the
/// server doesn't store; true when there is one. git issue sync uploads
/// the bytes before the refs, so readers can always fetch them.
fn missingBytes(ctx: *Context, verdicts: []const push_check.Verdict) bool {
    // The hook runs in the repository's git directory.
    const store: lfs_transfer.Store = .{ .io = ctx.io, .repo = "." };
    var missing = false;
    for (verdicts) |v| for (v.new_commits) |c| {
        if (c.parents.len > 1) continue;
        const block = issuez.format.trailers.parse(ctx.arena, c.message, .{}) catch continue;
        for (block.trailers) |t| {
            if (!std.ascii.eqlIgnoreCase(t.key, attachment_fmt.add_key)) continue;
            const spec = attachment_fmt.parseSpec(t.value) orelse continue;
            const sha = spec.sha256.slice();
            if (store.size(sha) == spec.size) continue;
            ctx.err.print(
                "error: {s}: the bytes of attachment {s} ({s}) are not on the server. " ++
                    "git issue sync uploads them before it pushes.\n",
                .{ v.update.ref, spec.name, sha },
            ) catch {};
            missing = true;
        }
    };
    return missing;
}

/// Prints the format check's problems; true when any refuses the push.
/// A relayer's commits by others are flagged, which is no news to them.
fn printProblems(ctx: *Context, verdicts: []const push_check.Verdict, relayed: bool) bool {
    var refused = false;
    for (verdicts) |v| for (v.problems) |p| {
        if (relayed and !p.rejects and p.kind == .author_mismatch) continue;
        const hex = if (p.commit) |c| c.hex() else null;
        ctx.err.print("{s}: {s}: {s}{s}{s}\n", .{
            if (p.rejects) "error" else "warning",
            v.update.ref,
            p.message,
            if (hex != null) " in " else "",
            if (hex) |h| h.slice()[0..12] else "",
        }) catch {};
        if (p.rejects) refused = true;
    };
    return refused;
}

/// An exit code when a pushed `refs/meta/public-policy` doesn't parse.
fn checkPushedPolicy(ctx: *Context, served: *GitProcess, updates: []const push_check.Update) ?u8 {
    for (updates) |u| {
        if (!std.mem.eql(u8, u.ref, policy_mod.ref)) continue;
        const new = u.new orelse continue;
        const files = tree_file.filesAt(GitProcess, served, ctx.arena, new) catch
            return ctx.fail("{s} must be a commit with a file named policy", .{policy_mod.ref});
        const found = tree_file.read(GitProcess, served, ctx.arena, files, policy_mod.file) catch
            null;
        const text = found orelse
            return ctx.fail("{s} must be a commit with a file named policy", .{policy_mod.ref});
        var diag: registry_mod.Diagnostic = .{};
        _ = policy_mod.Policy.parse(ctx.arena, text, &diag) catch |e| return switch (e) {
            error.OutOfMemory => ctx.oom(),
            error.InvalidPolicy => ctx.fail("the pushed policy is invalid: line {d}: {s}", .{
                diag.line, diag.message,
            }),
        };
    }
    return null;
}

/// Bans each of `emails` that no ID has, so that nobody can claim another
/// project's author with a first push, and lists them. An exit code when
/// the registry can't be saved.
fn banUnclaimed(
    ctx: *Context,
    store: *const registry_store.Store(GitProcess),
    snap: *registry_store.Store(GitProcess).Snapshot,
    emails: []const []const u8,
    message: []const u8,
) ?u8 {
    const arena = ctx.arena;
    var banned: std.ArrayList([]const u8) = .empty;
    for (emails) |email| {
        if (snap.registry.ownerOfEmail(email) != null) continue;
        snap.registry.giveEmail(.banned, email) catch |e| switch (e) {
            error.OutOfMemory => return ctx.oom(),
            else => continue, // not an email anyone can claim
        };
        banned.append(arena, email) catch return ctx.oom();
    }
    if (banned.items.len == 0) return null;
    _ = store.saveRegistry(arena, snap.*, message) catch |e|
        return ctx.fatal("can't save the registry: {t}", .{e});
    ctx.err.writeAll(
        \\warning: these authors' emails had no ID, so they are banned: nobody can
        \\warning: claim them with a first push. Lift a ban, or give the email to its
        \\warning: owner's ID, once you know whose key it is.
        \\
    ) catch {};
    for (banned.items) |a| ctx.err.print("warning:   {s}\n", .{a}) catch {};
    return null;
}

fn finish(
    ctx: *Context,
    store: *const registry_store.Store(GitProcess),
    snap: *registry_store.Store(GitProcess).Snapshot,
    created: bool,
    id: registry_mod.Id,
    fingerprint: []const u8,
    emails: []const []const u8,
) u8 {
    const arena = ctx.arena;

    if (created) {
        const message = std.fmt.allocPrint(
            arena,
            "Register ID {f} for {s}\n\nKey {s}",
            .{ id, emails[0], fingerprint },
        ) catch return ctx.oom();
        _ = store.saveRegistry(arena, snap.*, message) catch |e|
            return ctx.fatal("can't save the registry: {t}", .{e});
        ctx.err.print("Registered your key as ID {f}, with {s}.\n", .{ id, emails[0] }) catch {};
    }
    return context.exit_ok;
}

/// The author emails of the push's new commits, each once (ignoring
/// case), without sync's merge identity. A mirror state's commits are the
/// run's bookkeeping, not anyone's issues: they don't count.
fn authorEmails(
    arena: Allocator,
    verdicts: []const push_check.Verdict,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (verdicts) |v| if (v.kind != .mirror_state) for (v.new_commits) |c| {
        const email = c.author.email;
        if (std.ascii.eqlIgnoreCase(email, merge_email)) continue;
        for (out.items) |e| {
            if (std.ascii.eqlIgnoreCase(e, email)) break;
        } else try out.append(arena, email);
    };
    return out.items;
}

const ParseUpdatesError = error{BadLine} || Allocator.Error;

pub fn parseUpdates(
    arena: Allocator,
    format: object.ObjectFormat,
    input: []const u8,
) ParseUpdatesError![]const push_check.Update {
    var out: std.ArrayList(push_check.Update) = .empty;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const old = fields.next() orelse return error.BadLine;
        const new = fields.next() orelse return error.BadLine;
        const ref = fields.next() orelse return error.BadLine;
        if (fields.next() != null or ref.len == 0) return error.BadLine;
        try out.append(arena, .{
            .ref = ref,
            .old = try parseOid(format, old),
            .new = try parseOid(format, new),
        });
    }
    return out.items;
}

/// Null for git's all-zero ID, which stands for no ref.
fn parseOid(format: object.ObjectFormat, s: []const u8) error{BadLine}!?Oid {
    if (s.len != format.hexLen()) return error.BadLine;
    if (std.mem.trimStart(u8, s, "0").len == 0) return null;
    return Oid.parseHex(format, s) catch error.BadLine;
}

const testing = std.testing;

test parseUpdates {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zero: [40]u8 = @splat('0');
    const a: [40]u8 = @splat('a');
    const u = try parseUpdates(arena, .sha1, zero ++ " " ++ a ++ " refs/issues/x\n\n");
    try testing.expectEqual(1, u.len);
    try testing.expectEqual(null, u[0].old);
    try testing.expectEqualStrings("refs/issues/x", u[0].ref);
    try testing.expectError(error.BadLine, parseUpdates(arena, .sha1, "x y z\n"));
    try testing.expectError(error.BadLine, parseUpdates(arena, .sha1, zero ++ " " ++ a ++ "\n"));
}

test "the server's environment" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var env: std.process.Environ.Map = .init(arena);
    try env.put("GIT_DIR", ".");
    try env.put("GIT_QUARANTINE_PATH", "/q");
    try env.put("GIT_OBJECT_DIRECTORY", "/q");
    try env.put("PATH", "/usr/bin");
    const clean = try registry_store.serverEnviron(arena, &env);
    try testing.expectEqual(null, clean.get("GIT_DIR"));
    try testing.expectEqual(null, clean.get("GIT_QUARANTINE_PATH"));
    try testing.expectEqual(null, clean.get("GIT_OBJECT_DIRECTORY"));
    try testing.expectEqualStrings("/usr/bin", clean.get("PATH").?);
    try testing.expectEqualStrings(registry_store.server_email, clean.get("GIT_AUTHOR_EMAIL").?);
}
