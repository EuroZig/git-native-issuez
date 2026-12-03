//! `ssh git@<host> admin <command>`: the registry admins' commands. A
//! registry admin is named in `registry.git`'s own policy, by key or by
//! one of their emails.
//!
//!     admin show <ID | email | fingerprint>
//!     admin ban <email | *@domain>
//!     admin unban <email | *@domain | fingerprint>
//!     admin wildcard add <ID> <domain>
//!     admin wildcard remove <domain>
//!     admin give <email> <ID>
//!
//! A wildcard wins over the exact emails it covers; they stay, dormant, and
//! come back when it goes. Banning an email that an ID holds bans the
//! person: every key, email and wildcard of the ID. Banning an email that
//! is only covered by an ID's wildcard bans that email alone, and a banned
//! email wins over a wildcard. Unbanning frees one entry at a time, keys
//! included. `give` moves an exact email to an ID (`banned` included) from
//! whoever had it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const registry_mod = @import("registry.zig");
const Registry = registry_mod.Registry;
const Id = registry_mod.Id;
const policy_mod = @import("policy.zig");
const manage = @import("manage.zig");
const Outcome = manage.Outcome;

pub const usage =
    \\admin show <ID | email | fingerprint>
    \\admin ban <email | *@domain>
    \\admin unban <email | *@domain | fingerprint>
    \\admin wildcard add <ID> <domain>
    \\admin wildcard remove <domain>
    \\admin give <email> <ID>
    \\
;

/// `words` without the leading `admin`.
pub fn apply(
    arena: Allocator,
    registry: *Registry,
    registry_policy: policy_mod.Policy,
    fingerprint: []const u8,
    words: []const []const u8,
) Allocator.Error!Outcome {
    const me = registry.idOfKey(fingerprint);
    if (!try isRegistryAdmin(arena, registry, registry_policy, fingerprint))
        return refuse("only registry admins may run admin commands");
    if (words.len == 0) return .{ .out = usage };
    const cmd = words[0];
    const args = words[1..];

    if (std.mem.eql(u8, cmd, "show")) {
        if (args.len != 1) return refuse("admin show takes an ID, an email or a fingerprint");
        const id = lookup(registry, args[0]) orelse return refuse("nobody has that");
        return .{ .out = try show(arena, registry, id) };
    }
    if (std.mem.eql(u8, cmd, "ban") or std.mem.eql(u8, cmd, "unban")) {
        if (args.len != 1) return refuse("ban and unban take an email or *@domain");
        return if (std.mem.eql(u8, cmd, "ban"))
            ban(arena, registry, me, args[0])
        else
            unban(arena, registry, me, args[0]);
    }
    if (std.mem.eql(u8, cmd, "wildcard")) {
        if (args.len == 3 and std.mem.eql(u8, args[0], "add")) {
            const id = numberedId(registry, args[1]) orelse return refuse("no such ID");
            const domain = stripWildcard(args[2]);
            registry.addWildcard(id, domain) catch |e|
                return wildcardError(arena, registry, e, domain);
            const args2 = .{ domain, id };
            return done(arena, me, "*@{s} is ID {f}'s", "wildcard *@{s} for ID {f}", args2);
        }
        if (args.len == 2 and std.mem.eql(u8, args[0], "remove")) {
            const domain = stripWildcard(args[1]);
            registry.removeWildcard(domain) catch return refuse("there is no such wildcard");
            return done(arena, me, "Removed *@{s}", "remove the wildcard *@{s}", .{domain});
        }
        return refuse("admin wildcard add <ID> <domain> | remove <domain>");
    }
    if (std.mem.eql(u8, cmd, "give")) {
        if (args.len != 2) return refuse("admin give takes an email and an ID");
        const email = args[0];
        const id = Id.parse(args[1]) orelse return refuse("not an ID");
        if (std.mem.startsWith(u8, email, "*@")) return refuse("give moves exact emails");
        registry.giveEmail(id, email) catch |e| return switch (e) {
            error.UnknownId => refuse("no such ID"),
            error.InvalidEmail => refuse("not an email"),
            error.OutOfMemory => error.OutOfMemory,
            else => refuse("can't give that email"),
        };
        return done(arena, me, "{s} is ID {f}'s", "give {s} to ID {f}", .{ email, id });
    }
    return refuse("not an admin command. Run 'ssh git@<host> admin' for the list.");
}

/// Does the registry policy name this key, or one of its ID's emails?
pub fn isRegistryAdmin(
    arena: Allocator,
    registry: *const Registry,
    policy: policy_mod.Policy,
    fingerprint: []const u8,
) Allocator.Error!bool {
    const me = registry.idOfKey(fingerprint);
    if (me != .number) return false;
    var emails: std.ArrayList([]const u8) = .empty;
    for (try registry.emailsOf(arena, me)) |e| if (e.isExactMail() and !registry.isDormant(e))
        try emails.append(arena, e.value);
    return policy.isAdmin(fingerprint, emails.items);
}

fn ban(arena: Allocator, registry: *Registry, me: Id, what: []const u8) Allocator.Error!Outcome {
    if (std.mem.startsWith(u8, what, "*@")) {
        const domain = what[2..];
        registry.addWildcard(.banned, domain) catch |e|
            return wildcardError(arena, registry, e, domain);
        return done(arena, me, "Banned *@{s}", "ban *@{s}", .{domain});
    }
    const before = registry.ownerOfEmail(what);
    if (before != null and before.?.id == .banned) return refuse("that email is banned already");
    // The email is an ID's own: ban the person, all of them.
    if (before) |b| if (b.id == .number and !b.wildcard) {
        if (b.id.eql(me)) return refuse("that is one of your own emails");
        const moved = registry.banId(arena, b.id) catch |e| return switch (e) {
            error.OutOfMemory => error.OutOfMemory,
            else => refuse("can't ban that ID"),
        };
        var list: std.ArrayList(u8) = .empty;
        for (moved, 0..) |e, i| try list.print(arena, "{s}{s}:{s}", .{
            if (i > 0) ", " else "",
            e.type,
            e.value,
        });
        return done(arena, me, "Banned ID {f}: {s}", "ban ID {f}: {s}", .{ b.id, list.items });
    };
    registry.giveEmail(.banned, what) catch |e| return switch (e) {
        error.InvalidEmail => refuse("not an email"),
        error.OutOfMemory => error.OutOfMemory,
        else => refuse("can't ban that email"),
    };
    return done(arena, me, "Banned {s}", "ban {s}", .{what});
}

fn unban(arena: Allocator, registry: *Registry, me: Id, what: []const u8) Allocator.Error!Outcome {
    if (std.mem.startsWith(u8, what, "SHA256:")) {
        if (registry.idOfKey(what) != .banned) return refuse("that key isn't banned");
        _ = registry.removeKey(.banned, what) catch return refuse("that key isn't banned");
        return done(arena, me, "Unbanned the key {s}: it has no ID now", "unban {s}", .{what});
    }
    if (std.mem.startsWith(u8, what, "*@")) {
        const domain = what[2..];
        const owner = registry.ownerOfEmail(try std.fmt.allocPrint(arena, "x@{s}", .{domain}));
        if (owner == null or !owner.?.wildcard or owner.?.id != .banned)
            return refuse("that domain isn't banned");
        registry.removeWildcard(domain) catch return refuse("that domain isn't banned");
        return done(arena, me, "Unbanned *@{s}", "unban *@{s}", .{domain});
    }
    registry.removeEmail(.banned, what) catch {
        const owner = registry.ownerOfEmail(what);
        if (owner != null and owner.?.id == .banned)
            return refuse("its domain is banned: unban the *@domain");
        return refuse("that email isn't banned");
    };
    return done(arena, me, "Unbanned {s}: anyone may claim it now", "unban {s}", .{what});
}

/// An ID by number, an email's owner or a key's ID.
fn lookup(registry: *const Registry, what: []const u8) ?Id {
    if (Id.parse(what)) |id| return id;
    if (std.mem.startsWith(u8, what, "SHA256:")) {
        const id = registry.idOfKey(what);
        return if (id == .anonymous) null else id;
    }
    return if (registry.ownerOfEmail(what)) |o| o.id else null;
}

fn numberedId(registry: *const Registry, text: []const u8) ?Id {
    const id = Id.parse(text) orelse return null;
    if (id != .number) return null;
    for (registry.entries.items) |e| if (e.id.eql(id) and e.isKey()) return id;
    return null;
}

fn show(arena: Allocator, registry: *const Registry, id: Id) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    w.print("ID {f}\n", .{id}) catch return error.OutOfMemory;
    for (registry.entries.items) |e| if (e.id.eql(id)) {
        const note = if (e.primary)
            "  (primary)"
        else if (registry.isDormant(e))
            "  (dormant)"
        else
            "";
        w.print("  {s}:{s}{s}\n", .{ e.type, e.value, note }) catch return error.OutOfMemory;
    };
    return aw.written();
}

fn stripWildcard(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "*@")) text[2..] else text;
}

fn wildcardError(
    arena: Allocator,
    registry: *const Registry,
    e: registry_mod.Error,
    domain: []const u8,
) Allocator.Error!Outcome {
    return switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidDomain => refuse("not a domain"),
        error.UnknownId => refuse("no such ID"),
        error.WildcardTaken => blk: {
            const probe = try std.fmt.allocPrint(arena, "x@{s}", .{domain});
            const owner = registry.ownerOfEmail(probe).?.id;
            break :blk refuse(try std.fmt.allocPrint(
                arena,
                "*@{s} is ID {f}'s already: remove that wildcard first",
                .{ domain, owner },
            ));
        },
        else => refuse("can't do that"),
    };
}

/// Success: `out_fmt` for the admin, `log_fmt` for the registry commit.
fn done(
    arena: Allocator,
    me: Id,
    comptime out_fmt: []const u8,
    comptime log_fmt: []const u8,
    args: anytype,
) Allocator.Error!Outcome {
    return .{
        .out = try std.fmt.allocPrint(arena, out_fmt ++ ".\n", args),
        .message = try std.fmt.allocPrint(arena, "Admin ID {f}: " ++ log_fmt, .{me} ++ args),
    };
}

fn refuse(why: []const u8) Outcome {
    return .{ .refuse = why };
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    reg: Registry,
    policy: policy_mod.Policy,

    /// ID 1 (SHA256:admin) is the registry admin; ID 2 (SHA256:bob) isn't.
    fn init(fx: *Fx) !void {
        fx.arena_state = .init(testing.allocator);
        const arena = fx.arena_state.allocator();
        fx.reg = .init(arena);
        _ = try fx.reg.createId("SHA256:admin", "admin@x.org");
        _ = try fx.reg.createId("SHA256:bob", "bob@corp.example");
        var diag: policy_mod.Diagnostic = .{};
        fx.policy = try policy_mod.Policy.parse(arena, "admin mail:admin@x.org\n", &diag);
    }

    fn run(fx: *Fx, key: []const u8, line: []const u8) !Outcome {
        const arena = fx.arena_state.allocator();
        var words: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        while (it.next()) |w| try words.append(arena, w);
        return apply(arena, &fx.reg, fx.policy, key, words.items);
    }

    fn ok(fx: *Fx, line: []const u8) ![]const u8 {
        const o = try fx.run("SHA256:admin", line);
        if (o.refuse) |why| {
            std.debug.print("refused: {s}\n", .{why});
            return error.TestUnexpectedResult;
        }
        try testing.expect(std.mem.startsWith(u8, o.message orelse "Admin ID 1: ", "Admin ID 1: "));
        return o.out;
    }

    fn refused(fx: *Fx, line: []const u8, why: []const u8) !void {
        const o = try fx.run("SHA256:admin", line);
        try testing.expect(o.message == null);
        try testing.expectEqualStrings(why, o.refuse orelse "(not refused)");
    }
};

test "only registry admins" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    for ([_][]const u8{ "SHA256:bob", "SHA256:nobody" }) |key| {
        const o = try fx.run(key, "ban spam@x.org");
        try testing.expectEqualStrings("only registry admins may run admin commands", o.refuse.?);
    }
    try testing.expectEqualStrings(usage, try fx.ok(""));
}

test "ban and unban exact emails" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    try testing.expectEqualStrings("Banned spam@x.org.\n", try fx.ok("ban spam@x.org"));
    try fx.refused("ban spam@x.org", "that email is banned already");
    // An ID's own email: the whole person goes.
    try testing.expectEqualStrings(
        "Banned ID 2: ssh:SHA256:bob, mail:bob@corp.example.\n",
        try fx.ok("ban bob@corp.example"),
    );
    try testing.expectEqual(Id.banned, fx.reg.idOfKey("SHA256:bob"));
    try fx.refused("ban admin@x.org", "that is one of your own emails");

    // Back one entry at a time.
    try testing.expectEqualStrings(
        "Unbanned bob@corp.example: anyone may claim it now.\n",
        try fx.ok("unban bob@corp.example"),
    );
    try testing.expectEqual(null, fx.reg.ownerOfEmail("bob@corp.example"));
    try fx.refused("unban bob@corp.example", "that email isn't banned");
    try testing.expectEqual(Id.banned, fx.reg.idOfKey("SHA256:bob"));
    try testing.expectEqualStrings(
        "Unbanned the key SHA256:bob: it has no ID now.\n",
        try fx.ok("unban SHA256:bob"),
    );
    try testing.expectEqual(Id.anonymous, fx.reg.idOfKey("SHA256:bob"));
    try fx.refused("unban SHA256:bob", "that key isn't banned");
}

test "an email under someone's wildcard is banned alone" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    _ = try fx.ok("wildcard add 2 corp.example");
    try testing.expectEqualStrings("Banned eve@corp.example.\n", try fx.ok("ban eve@corp.example"));
    try testing.expectEqual(Id.banned, fx.reg.ownerOfEmail("eve@corp.example").?.id);
    try testing.expect(fx.reg.emailBelongsTo("bob@corp.example", .{ .number = 2 }));
}

test "domain bans and wildcards" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    try testing.expectEqualStrings("Banned *@spam.example.\n", try fx.ok("ban *@spam.example"));
    try fx.refused("unban x@spam.example", "its domain is banned: unban the *@domain");
    try testing.expectEqualStrings("Unbanned *@spam.example.\n", try fx.ok("unban *@spam.example"));
    try fx.refused("unban *@spam.example", "that domain isn't banned");

    // A company's domain to ID 1: bob's exact email goes dormant.
    const added = try fx.ok("wildcard add 1 corp.example");
    try testing.expectEqualStrings("*@corp.example is ID 1's.\n", added);
    try testing.expect(!fx.reg.emailBelongsTo("bob@corp.example", .{ .number = 2 }));
    const taken = "*@corp.example is ID 1's already: remove that wildcard first";
    try fx.refused("ban *@corp.example", taken);
    try fx.refused("wildcard add 99 other.example", "no such ID");
    const removed = try fx.ok("wildcard remove *@corp.example");
    try testing.expectEqualStrings("Removed *@corp.example.\n", removed);
    try testing.expect(fx.reg.emailBelongsTo("bob@corp.example", .{ .number = 2 }));
}

test "give and show" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.arena_state.deinit();
    try testing.expectEqualStrings(
        "bob@corp.example is ID 1's.\n",
        try fx.ok("give bob@corp.example 1"),
    );
    try testing.expectEqualStrings(
        "ID 1\n  ssh:SHA256:admin\n  mail:admin@x.org  (primary)\n  mail:bob@corp.example\n",
        try fx.ok("show bob@corp.example"),
    );
    try testing.expectEqualStrings("ID 2\n  ssh:SHA256:bob\n", try fx.ok("show SHA256:bob"));
    try fx.refused("show nobody@x.org", "nobody has that");
    try fx.refused("give *@corp.example 1", "give moves exact emails");
    try fx.refused("give a@x.org 99", "no such ID");
}
