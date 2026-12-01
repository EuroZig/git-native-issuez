//! The commands a user runs as `ssh git@<host> <command>`, on their own
//! ID: the ID of the key they connect with.
//!
//!     whoami
//!     keys list | add <type> <base64> [comment] | remove <fingerprint> [--yes]
//!     emails list | add <email> | remove <email> [--yes] | primary <email>
//!
//! `keys add` without a key reads it from stdin
//! (`ssh git@<host> keys add < key.pub`). A key without an ID signs up with
//! `emails add`, when the registry policy lets anonymous users register.
//!
//! Freeing an email (`emails remove`, or removing the last key, which
//! deletes the ID) needs `--yes`: without it the command says what it
//! would free and why that matters, and changes nothing. ssh gives these
//! commands no terminal to ask on.

const std = @import("std");
const Allocator = std.mem.Allocator;
const context = @import("context.zig");
const Context = context.Context;
const registry_mod = @import("registry.zig");
const Registry = registry_mod.Registry;
const Id = registry_mod.Id;
const policy_mod = @import("policy.zig");
const registry_store = @import("registry_store.zig");
const admin = @import("admin.zig");
const GitProcess = @import("issuez").backend.GitProcess;

/// What a command did. `message` is the registry commit's, when it changed
/// the registry.
pub const Outcome = struct {
    out: []const u8 = "",
    /// Null: success.
    refuse: ?[]const u8 = null,
    message: ?[]const u8 = null,
};

pub const commands = [_][]const u8{ "whoami", "keys", "emails", "admin" };

/// Runs `words` (the command and its arguments) for the key `fingerprint`
/// on `registry`, which it changes when the command does. `stdin_key` is
/// what `keys add` reads when it has no key arguments.
pub fn apply(
    arena: Allocator,
    registry: *Registry,
    registry_policy: policy_mod.Policy,
    fingerprint: []const u8,
    words: []const []const u8,
    stdin_key: ?[]const u8,
) Allocator.Error!Outcome {
    if (std.mem.eql(u8, words[0], "admin"))
        return admin.apply(arena, registry, registry_policy, fingerprint, words[1..]);
    const id = registry.idOfKey(fingerprint);
    const cmd = words[0];
    const sub: []const u8 = if (words.len > 1) words[1] else "list";
    const rest = if (words.len > 2) words[2..] else &[_][]const u8{};

    if (std.mem.eql(u8, cmd, "whoami")) {
        if (words.len > 1) return refuse("whoami takes no arguments");
        return .{ .out = try describe(arena, registry, id, fingerprint, .all) };
    }
    const is_keys = std.mem.eql(u8, cmd, "keys");
    if (!is_keys and !std.mem.eql(u8, cmd, "emails")) return refuse("not a command");

    if (std.mem.eql(u8, sub, "list")) {
        if (rest.len > 0) return refuse("list takes no arguments");
        const section: Section = if (is_keys) .keys else .emails;
        return .{ .out = try describe(arena, registry, id, fingerprint, section) };
    }

    // Signing up: the one change a key without an ID may make.
    if (id == .anonymous) {
        if (is_keys or !std.mem.eql(u8, sub, "add")) return refuse(
            "this key has no ID yet. Sign up with 'emails add <email>', " ++
                "or push commits of yours: the first push registers the key",
        );
        if (rest.len != 1) return refuse("emails add takes one email");
        if (!registry_policy.allows(.anonymous, .register, false))
            return refuse("this server doesn't take new users");
        const new = registry.createId(fingerprint, rest[0]) catch |e|
            return refuseError(arena, e, rest[0]);
        return .{
            .out = try std.fmt.allocPrint(arena, "Registered your key as ID {f}, with {s}.\n", .{
                new, rest[0],
            }),
            .message = try std.fmt.allocPrint(arena, "Register ID {f} for {s}\n\nKey {s}", .{
                new, rest[0], fingerprint,
            }),
        };
    }

    return if (is_keys)
        keys(arena, registry, id, fingerprint, sub, rest, stdin_key)
    else
        emails(arena, registry, id, sub, rest);
}

fn keys(
    arena: Allocator,
    registry: *Registry,
    id: Id,
    current: []const u8,
    sub: []const u8,
    rest: []const []const u8,
    stdin_key: ?[]const u8,
) Allocator.Error!Outcome {
    if (std.mem.eql(u8, sub, "add")) {
        // `<type> <base64> [comment]`, from the arguments or stdin.
        const line = if (rest.len > 0)
            try std.mem.join(arena, " ", rest)
        else
            stdin_key orelse return refuse("keys add needs a public key, or one on stdin");
        var words = std.mem.tokenizeAny(u8, line, " \t\r\n");
        _ = words.next() orelse return refuse("keys add needs a public key");
        const key = words.next() orelse return refuse("not a public key: <type> <base64>");
        var buf: [50]u8 = undefined;
        const fp = registry_mod.fingerprintOf(key, &buf) orelse
            return refuse("not a public key: <type> <base64>");
        const owner = registry.idOfKey(fp);
        if (owner.eql(id)) return refuse("that key is already yours");
        registry.addKey(id, fp) catch |e| return refuseError(arena, e, fp);
        return .{
            .out = try std.fmt.allocPrint(arena, "Added the key {s}.\n", .{fp}),
            .message = try std.fmt.allocPrint(arena, "ID {f}: add the key {s}", .{ id, fp }),
        };
    }
    if (std.mem.eql(u8, sub, "remove")) {
        const args = try withoutYes(arena, rest);
        if (args.words.len != 1) return refuse("keys remove takes one fingerprint");
        const fp = args.words[0];
        const own = try registry.keysOf(arena, id);
        const listed = for (own) |k| {
            if (std.mem.eql(u8, k.value, fp)) break true;
        } else false;
        if (!listed) return refuse("that key isn't one of yours (see 'keys list')");
        if (own.len == 1 and !args.yes) {
            const mails = try registry.emailsOf(arena, id);
            return refuse(try lastKeyWarning(arena, id, mails));
        }
        const removal = registry.removeKey(id, fp) catch |e| return refuseError(arena, e, fp);
        const note = if (std.mem.eql(u8, fp, current)) " You are connected with it." else "";
        if (removal.id_deleted) return .{
            .out = try std.fmt.allocPrint(
                arena,
                "Removed your last key: ID {f} is gone, and its emails are free again.\n",
                .{id},
            ),
            .message = try std.fmt.allocPrint(arena, "Delete ID {f} with its last key {s}", .{
                id, fp,
            }),
        };
        return .{
            .out = try std.fmt.allocPrint(arena, "Removed the key {s}.{s}\n", .{ fp, note }),
            .message = try std.fmt.allocPrint(arena, "ID {f}: remove the key {s}", .{ id, fp }),
        };
    }
    return refuse("keys takes list, add or remove");
}

fn emails(
    arena: Allocator,
    registry: *Registry,
    id: Id,
    sub: []const u8,
    rest: []const []const u8,
) Allocator.Error!Outcome {
    if (std.mem.eql(u8, sub, "add")) {
        if (rest.len != 1) return refuse("emails add takes one email");
        if (registry.emailBelongsTo(rest[0], id)) {
            if (registry.ownerOfEmail(rest[0]).?.wildcard) {
                // Listed under the ID's own wildcard, for `primary`.
            } else return refuse("that email is already yours");
        }
        registry.addEmail(id, rest[0]) catch |e| return refuseError(arena, e, rest[0]);
        return .{
            .out = try std.fmt.allocPrint(arena, "Added {s}.\n", .{rest[0]}),
            .message = try std.fmt.allocPrint(arena, "ID {f}: add {s}", .{ id, rest[0] }),
        };
    }
    if (std.mem.eql(u8, sub, "remove")) {
        const args = try withoutYes(arena, rest);
        if (args.words.len != 1) return refuse("emails remove takes one email");
        const email = args.words[0];
        if (!args.yes) return refuse(try freeWarning(arena, &.{email}, "Removing it"));
        registry.removeEmail(id, email) catch |e| switch (e) {
            error.NotFound => return refuse("that email isn't one of yours (see 'emails list')"),
            else => return refuseError(arena, e, email),
        };
        return .{
            .out = try std.fmt.allocPrint(
                arena,
                "Removed {s}: anyone may claim it now.\n",
                .{email},
            ),
            .message = try std.fmt.allocPrint(arena, "ID {f}: remove {s}", .{ id, email }),
        };
    }
    if (std.mem.eql(u8, sub, "primary")) {
        if (rest.len != 1) return refuse("emails primary takes one email");
        registry.setPrimary(id, rest[0]) catch |e| switch (e) {
            error.NotFound => return refuse("that email isn't one of yours (see 'emails list')"),
            error.InvalidEmail => return refuse("a wildcard can't be primary"),
            else => return refuseError(arena, e, rest[0]),
        };
        return .{
            .out = try std.fmt.allocPrint(arena, "{s} is your primary email.\n", .{rest[0]}),
            .message = try std.fmt.allocPrint(arena, "ID {f}: primary {s}", .{ id, rest[0] }),
        };
    }
    return refuse("emails takes list, add, remove or primary");
}

/// Runs a command for the key `fingerprint`, under the registry lock, and
/// commits what it changes.
pub fn main(ctx: *Context, fingerprint: []const u8, words: []const []const u8) u8 {
    const arena = ctx.arena;
    const env = registry_store.serverEnviron(arena, ctx.environ_map) catch return ctx.oom();
    const lock_path = ctx.layout.registryLock(arena) catch return ctx.oom();
    const lock = registry_store.lock(ctx.io, lock_path) catch |e|
        return ctx.fatal("can't lock the registry: {t}", .{e});
    defer lock.close(ctx.io);
    const reg_path = ctx.layout.registry(arena) catch return ctx.oom();
    var git = GitProcess.open(ctx.io, ctx.gpa, .{ .path = reg_path, .environ_map = env }) catch |e|
        return ctx.fatal("can't open the registry: {t}", .{e});
    defer git.close();
    const store = registry_store.Store(GitProcess).init(&git);
    var diag: registry_mod.Diagnostic = .{};
    var snap = store.load(arena, &diag) catch |e|
        return ctx.fatal("can't read the registry: {t} (line {d}: {s})", .{
            e, diag.line, diag.message,
        });
    const policy_text = store.readFile(arena, snap, registry_store.policy_file) catch |e|
        return ctx.fatal("can't read the registry policy: {t}", .{e});
    const policy = policy_mod.Policy.parse(arena, policy_text orelse "", &diag) catch |e|
        return ctx.fatal("the registry policy is invalid: {t} (line {d}: {s})", .{
            e, diag.line, diag.message,
        });

    const wants_stdin = words.len == 2 and std.mem.eql(u8, words[0], "keys") and
        std.mem.eql(u8, words[1], "add");
    const stdin_key: ?[]const u8 = if (wants_stdin)
        std.Io.Dir.cwd().readFileAlloc(ctx.io, "/dev/stdin", arena, .limited(64 * 1024)) catch
            null
    else
        null;

    const outcome = apply(arena, &snap.registry, policy, fingerprint, words, stdin_key) catch
        return ctx.oom();
    if (outcome.refuse) |why| return ctx.fail("{s}", .{why});
    if (outcome.message) |message| {
        _ = store.saveRegistry(arena, snap, message) catch |e|
            return ctx.fatal("can't save the registry: {t}", .{e});
    }
    ctx.out.writeAll(outcome.out) catch return context.exit_error;
    return context.exit_ok;
}

const Section = enum { all, keys, emails };

fn describe(
    arena: Allocator,
    registry: *const Registry,
    id: Id,
    current: []const u8,
    section: Section,
) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    describeTo(w, arena, registry, id, current, section) catch return error.OutOfMemory;
    return aw.written();
}

fn describeTo(
    w: *std.Io.Writer,
    arena: Allocator,
    registry: *const Registry,
    id: Id,
    current: []const u8,
    section: Section,
) !void {
    if (id == .anonymous) {
        try w.print(
            "This key ({s}) has no ID yet. Push commits of yours, or run " ++
                "'emails add <email>', to register it.\n",
            .{current},
        );
        return;
    }
    if (section == .all) try w.print("ID {f}\n", .{id});
    if (section != .emails) {
        if (section == .all) try w.writeAll("Keys:\n");
        for (try registry.keysOf(arena, id)) |k| try w.print("  {s}{s}\n", .{
            k.value,
            if (std.mem.eql(u8, k.value, current)) "  (this key)" else "",
        });
    }
    if (section != .keys) {
        if (section == .all) try w.writeAll("Emails:\n");
        for (try registry.emailsOf(arena, id)) |e| {
            const note = if (e.primary)
                "  (primary)"
            else if (e.isWildcard())
                "  (every email of the domain)"
            else if (registry.isDormant(e))
                "  (dormant: another ID's wildcard covers it)"
            else
                "";
            try w.print("  {s}{s}\n", .{ e.value, note });
        }
    }
}

fn freeWarning(
    arena: Allocator,
    mails: []const []const u8,
    what: []const u8,
) Allocator.Error![]const u8 {
    const list = try std.mem.join(arena, ", ", mails);
    return std.fmt.allocPrint(
        arena,
        "{s} frees {s} at once. Whoever claims an email next becomes the author " ++
            "of its old issues and comments for every rule of the policy: they own " ++
            "the issues it opened. Run the command again with --yes to go ahead.",
        .{ what, list },
    );
}

fn lastKeyWarning(
    arena: Allocator,
    id: Id,
    mails: []const registry_mod.Entry,
) Allocator.Error![]const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    for (mails) |m| try names.append(arena, m.value);
    const what = try std.fmt.allocPrint(
        arena,
        "This is your last key: removing it deletes ID {f} and",
        .{id},
    );
    if (names.items.len == 0) return std.fmt.allocPrint(
        arena,
        "This is your last key: removing it deletes ID {f}. " ++
            "Run the command again with --yes to go ahead.",
        .{id},
    );
    return freeWarning(arena, names.items, what);
}

fn withoutYes(
    arena: Allocator,
    words: []const []const u8,
) Allocator.Error!struct { words: []const []const u8, yes: bool } {
    var out: std.ArrayList([]const u8) = .empty;
    var yes = false;
    for (words) |w| {
        if (std.mem.eql(u8, w, "--yes")) yes = true else try out.append(arena, w);
    }
    return .{ .words = out.items, .yes = yes };
}

fn refuse(why: []const u8) Outcome {
    return .{ .refuse = why };
}

fn refuseError(
    arena: Allocator,
    e: registry_mod.Error,
    subject: []const u8,
) Allocator.Error!Outcome {
    return refuse(switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.EmailTaken => try std.fmt.allocPrint(
            arena,
            "{s} belongs to another user",
            .{subject},
        ),
        error.EmailBanned => try std.fmt.allocPrint(arena, "{s} is banned", .{subject}),
        error.InvalidEmail => try std.fmt.allocPrint(arena, "'{s}' is not an email", .{subject}),
        error.InvalidKey => "not a public key",
        error.KeyTaken => "that key belongs to another user",
        error.NotFound => "not found",
        error.UnknownId, error.InvalidDomain, error.WildcardTaken => try std.fmt.allocPrint(
            arena,
            "can't do that: {t}",
            .{e},
        ),
    });
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

const key_a = "SHA256:MNbl9IHFNMvUvOn80iFI+nX2hIdzye1sJTvPphRiy8k";
const key_a_line =
    "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC5S7VLGxBa94NJU+CZCwjgXs/jUKxruM8HuREZ6SI2H a";
const key_b = "SHA256:bbbb";

const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    reg: Registry,
    policy: policy_mod.Policy,

    fn init(fx: *Fx) !void {
        fx.arena_state = .init(testing.allocator);
        const arena = fx.arena_state.allocator();
        fx.reg = .init(arena);
        fx.policy = try policy_mod.Policy.default(arena);
    }

    fn run(fx: *Fx, key: []const u8, line: []const u8) !Outcome {
        const arena = fx.arena_state.allocator();
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        while (it.next()) |w| try words.append(arena, w);
        return apply(arena, &fx.reg, fx.policy, key, words.items, null);
    }

    fn ok(fx: *Fx, key: []const u8, line: []const u8) ![]const u8 {
        const o = try fx.run(key, line);
        if (o.refuse) |why| {
            std.debug.print("refused: {s}\n", .{why});
            return error.TestUnexpectedResult;
        }
        return o.out;
    }

    fn refused(fx: *Fx, key: []const u8, line: []const u8, why: []const u8) !void {
        const o = try fx.run(key, line);
        try testing.expect(o.message == null);
        if (o.refuse == null or std.mem.indexOf(u8, o.refuse.?, why) == null) {
            std.debug.print("wanted a refusal with '{s}', got {?s}\n", .{ why, o.refuse });
            return error.TestUnexpectedResult;
        }
    }
};

test "sign up, whoami, emails" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();

    try testing.expect(std.mem.indexOf(u8, try fx.ok(key_b, "whoami"), "has no ID yet") != null);
    try fx.refused(key_b, "keys list x", "takes no arguments");
    try fx.refused(key_b, "emails remove b@x.org", "has no ID yet");
    try testing.expectEqualStrings(
        "Registered your key as ID 1, with b@x.org.\n",
        try fx.ok(key_b, "emails add b@x.org"),
    );
    try testing.expectEqualStrings("Added b2@x.org.\n", try fx.ok(key_b, "emails add b2@x.org"));
    try fx.refused(key_b, "emails add B2@x.org", "already yours");
    try testing.expectEqualStrings(
        "b2@x.org is your primary email.\n",
        try fx.ok(key_b, "emails primary b2@x.org"),
    );
    try testing.expectEqualStrings(
        "ID 1\nKeys:\n  SHA256:bbbb  (this key)\nEmails:\n  b@x.org\n  b2@x.org  (primary)\n",
        try fx.ok(key_b, "whoami"),
    );

    // Someone else's.
    _ = try fx.ok(key_a, "emails add a@x.org");
    try fx.refused(key_a, "emails add b@x.org", "b@x.org belongs to another user");
    try fx.refused(key_a, "emails remove b@x.org --yes", "isn't one of yours");
}

test "removing an email needs --yes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    _ = try fx.ok(key_b, "emails add b@x.org");
    _ = try fx.ok(key_b, "emails add old@x.org");
    try fx.refused(key_b, "emails remove old@x.org", "frees old@x.org at once");
    try testing.expect(fx.reg.emailBelongsTo("old@x.org", .{ .number = 1 }));
    _ = try fx.ok(key_b, "emails remove old@x.org --yes");
    try testing.expectEqual(null, fx.reg.ownerOfEmail("old@x.org"));
}

test "keys: add from the arguments or stdin, the last one needs --yes" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    _ = try fx.ok(key_b, "emails add b@x.org");
    try testing.expectEqualStrings(
        "Added the key " ++ key_a ++ ".\n",
        try fx.ok(key_b, "keys add " ++ key_a_line),
    );
    try fx.refused(key_b, "keys add " ++ key_a_line, "already yours");
    try fx.refused(key_b, "keys add ssh-ed25519 !!", "not a public key");

    // From stdin, as `keys add < key.pub`.
    var other: Fx = undefined;
    try other.init();
    defer other.arena_state.deinit();
    _ = try other.ok(key_b, "emails add c@x.org");
    const arena = other.arena_state.allocator();
    const o = try apply(arena, &other.reg, other.policy, key_b, &.{ "keys", "add" }, key_a_line);
    try testing.expect(o.refuse == null);
    try testing.expect(other.reg.idOfKey(key_a).eql(.{ .number = 1 }));

    try testing.expectEqualStrings(
        "Removed the key SHA256:bbbb. You are connected with it.\n",
        try fx.ok(key_b, "keys remove SHA256:bbbb"),
    );
    try fx.refused(key_a, "keys remove SHA256:bbbb", "isn't one of yours");
    const last = "This is your last key: removing it deletes ID 1";
    try fx.refused(key_a, "keys remove " ++ key_a, last);
    try fx.refused(key_a, "keys remove " ++ key_a, "frees b@x.org at once");
    try testing.expectEqualStrings(
        "Removed your last key: ID 1 is gone, and its emails are free again.\n",
        try fx.ok(key_a, "keys remove " ++ key_a ++ " --yes"),
    );
    try testing.expectEqual(null, fx.reg.ownerOfEmail("b@x.org"));
}

test "closed signups" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    var diag: policy_mod.Diagnostic = .{};
    const closed = "anonymous deny register\n";
    fx.policy = try policy_mod.Policy.parse(fx.arena_state.allocator(), closed, &diag);
    try fx.refused(key_b, "emails add b@x.org", "doesn't take new users");
}
