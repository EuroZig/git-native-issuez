//! The policy: who the admins are, and what each role may do. A served
//! repository keeps it as the file `policy` in `refs/meta/public-policy`, which
//! only its admins may push. `registry.git` has one too, beside the
//! registry: its admins are the registry admins.
//!
//!     # comments and blank lines are ignored
//!     admin mail:carol@example.org
//!     admin ssh:SHA256:Kd82...
//!     relay ssh:SHA256:Mx31...
//!
//!     user allow create comment react
//!     user allow own:description own:field:Title own:field:State
//!     user deny field:X-Locked
//!
//! Roles: `anonymous` (a key no ID has), `user` (an ID), `admin` (an ID
//! with a key or an email that an `admin` line names). Actions:
//!
//!     register        a first push creates an ID (anonymous only)
//!     create          create an issue
//!     comment         comment on an issue
//!     react           react to an issue or a comment
//!     moderate        edit, delete or restore someone else's comment
//!     description     edit an issue's description
//!     field:<Key>     change a field, `field:*` for every field
//!     locked          write to a locked issue
//!     attachments     add, rename or remove attachments; for anonymous,
//!                     upload their bytes before the first push registers
//!     milestones      push milestones
//!     numbers         give issue numbers (X-Number)
//!     purge           push tombstones
//!     refs            push refs outside the issue namespaces
//!     all             every action
//!
//! `own:` limits an action to the issues whose root the pusher's ID
//! authored (comment, react, moderate, description, field, locked,
//! attachments). Editing one's own comment is `comment`. The anonymous
//! role has two actions only: `register`, and `attachments`, which lets a
//! key upload an attachment's bytes before its first push gives it an ID
//! (git issue sync uploads before it pushes).
//! An action is allowed when an `allow` rule of the role matches and no
//! `deny` rule does. A role with no rules in the file keeps its defaults
//! (`defaults` below); the first rule for a role replaces them all.
//!
//! A `relay` line names a relayer by key or email, as `admin` lines name
//! admins: a key, usually a mirror's, that may push commits by other
//! authors. The author rule doesn't apply to its pushes; the rules apply
//! for its role. No rule and no `all` gives this, and nobody has it by
//! default.

const std = @import("std");
const Allocator = std.mem.Allocator;
const tree_file = @import("tree_file.zig");
const registry = @import("registry.zig");

/// Under `refs/meta/`, like Gerrit's `refs/meta/config`: git's
/// receive-pack refuses a ref with one level under `refs/`.
pub const ref = "refs/meta/public-policy";
pub const file = "policy";

pub const Role = enum { anonymous, user, admin };

pub const Action = union(enum) {
    register,
    create,
    comment,
    react,
    moderate,
    description,
    /// A trailer key, compared ignoring case. In a rule, null is `field:*`.
    field: ?[]const u8,
    locked,
    attachments,
    milestones,
    numbers,
    purge,
    refs,
    /// Only in rules.
    all,

    fn parse(text: []const u8) ?Action {
        if (std.mem.startsWith(u8, text, "field:")) {
            const key = text["field:".len..];
            if (std.mem.eql(u8, key, "*")) return .{ .field = null };
            if (!validKey(key)) return null;
            return .{ .field = key };
        }
        if (std.mem.eql(u8, text, "field")) return null;
        const tag = std.meta.stringToEnum(std.meta.Tag(Action), text) orelse return null;
        return switch (tag) {
            .field => unreachable,
            inline else => |t| t,
        };
    }

    /// May a rule limit it to the pusher's own issues?
    fn ownable(a: Action) bool {
        return switch (a) {
            .comment, .react, .moderate, .description, .field, .locked, .attachments => true,
            else => false,
        };
    }

    /// Does the rule's action cover `wanted`?
    fn covers(rule: Action, wanted: Action) bool {
        if (rule == .all) return true;
        if (std.meta.activeTag(rule) != std.meta.activeTag(wanted)) return false;
        if (rule != .field) return true;
        const key = rule.field orelse return true;
        const want = wanted.field orelse return false;
        return std.ascii.eqlIgnoreCase(key, want);
    }

    pub fn format(a: Action, w: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (a) {
            .field => |k| try w.print("field:{s}", .{k orelse "*"}),
            else => try w.writeAll(@tagName(a)),
        }
    }
};

pub const Rule = struct {
    role: Role,
    allow: bool,
    /// Only on the pusher's own issues.
    own: bool,
    action: Action,
};

/// What an `admin` or a `relay` line names.
pub const Named = struct {
    /// `ssh` or `mail`.
    type: []const u8,
    value: []const u8,
};

pub const Admin = Named;

/// What the file doesn't say.
pub const defaults =
    \\anonymous allow register attachments
    \\user allow create comment react attachments
    \\user allow own:description own:field:Title own:field:State
    \\admin allow all
    \\
;

pub const Diagnostic = registry.Diagnostic;

const only_anonymous =
    "register is anonymous's alone, and anonymous has only register and attachments";
pub const ParseError = error{InvalidPolicy} || Allocator.Error;

pub const Policy = struct {
    admins: []const Admin,
    relayers: []const Named = &.{},
    rules: []const Rule,

    /// Strings point into `text`, which must outlive the policy.
    pub fn parse(arena: Allocator, text: []const u8, diag: *Diagnostic) ParseError!Policy {
        var lists: Lists = .{};
        try parseInto(arena, text, diag, &lists);

        var default_diag: Diagnostic = .{};
        var default_lists: Lists = .{};
        parseInto(arena, defaults, &default_diag, &default_lists) catch unreachable;
        for (default_lists.rules.items) |r| {
            if (!lists.stated.contains(r.role)) try lists.rules.append(arena, r);
        }
        return .{
            .admins = lists.admins.items,
            .relayers = lists.relayers.items,
            .rules = lists.rules.items,
        };
    }

    /// No file: no admins, the defaults.
    pub fn default(arena: Allocator) Allocator.Error!Policy {
        var diag: Diagnostic = .{};
        return parse(arena, "", &diag) catch |e| switch (e) {
            error.InvalidPolicy => unreachable,
            error.OutOfMemory => |oom| oom,
        };
    }

    /// Is the user with this key and these (active) emails an admin?
    pub fn isAdmin(p: Policy, fingerprint: []const u8, emails: []const []const u8) bool {
        return names(p.admins, fingerprint, emails);
    }

    /// May the user with this key and these (active) emails push commits
    /// by other authors?
    pub fn isRelayer(p: Policy, fingerprint: []const u8, emails: []const []const u8) bool {
        return names(p.relayers, fingerprint, emails);
    }

    fn names(list: []const Named, fingerprint: []const u8, emails: []const []const u8) bool {
        for (list) |n| {
            if (std.mem.eql(u8, n.type, "ssh")) {
                if (std.mem.eql(u8, n.value, fingerprint)) return true;
            } else for (emails) |e| {
                if (std.ascii.eqlIgnoreCase(n.value, e)) return true;
            }
        }
        return false;
    }

    /// May `role` do `action`, on an issue it owns or not?
    pub fn allows(p: Policy, role: Role, action: Action, owner: bool) bool {
        std.debug.assert(action != .all and !(action == .field and action.field == null));
        var allowed = false;
        for (p.rules) |r| {
            if (r.role != role or (r.own and !owner) or !r.action.covers(action)) continue;
            if (!r.allow) return false;
            allowed = true;
        }
        return allowed;
    }
};

const Lists = struct {
    admins: std.ArrayList(Admin) = .empty,
    relayers: std.ArrayList(Named) = .empty,
    rules: std.ArrayList(Rule) = .empty,
    /// The roles the file has rules for.
    stated: std.EnumSet(Role) = .empty,
};

fn parseInto(arena: Allocator, text: []const u8, diag: *Diagnostic, lists: *Lists) ParseError!void {
    var line_no: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        line_no += 1;
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var words = std.mem.tokenizeAny(u8, line, " \t");
        const first = words.next().?;
        const second = words.next() orelse return fail(diag, line_no, "expected more words");
        if (std.mem.eql(u8, first, "relay")) {
            try parseNamed(arena, &lists.relayers, .relayer, second, &words, diag, line_no);
            continue;
        }
        const role = std.meta.stringToEnum(Role, first) orelse
            return fail(diag, line_no, "not a role: anonymous, user or admin");

        if (role == .admin and !std.mem.eql(u8, second, "allow") and
            !std.mem.eql(u8, second, "deny"))
        {
            try parseNamed(arena, &lists.admins, .admin, second, &words, diag, line_no);
            continue;
        }

        const allow = if (std.mem.eql(u8, second, "allow"))
            true
        else if (std.mem.eql(u8, second, "deny"))
            false
        else
            return fail(diag, line_no, "expected allow or deny");
        var any = false;
        while (words.next()) |word| {
            any = true;
            const own = std.mem.startsWith(u8, word, "own:");
            const name = if (own) word["own:".len..] else word;
            const action = Action.parse(name) orelse {
                const msg = try std.fmt.allocPrint(arena, "not an action: {s}", .{name});
                return fail(diag, line_no, msg);
            };
            if (own and !action.ownable()) {
                const msg = try std.fmt.allocPrint(arena, "{s} has no own: form", .{name});
                return fail(diag, line_no, msg);
            }
            const misplaced = if (role == .anonymous)
                action != .register and action != .attachments
            else
                action == .register;
            if (misplaced) return fail(diag, line_no, only_anonymous);
            try lists.rules.append(arena, .{
                .role = role,
                .allow = allow,
                .own = own,
                .action = action,
            });
        }
        if (!any) return fail(diag, line_no, "expected actions");
        lists.stated.insert(role);
    }
}

const Noun = enum { admin, relayer };

/// The rest of an `admin` or a `relay` line: one `ssh:` or `mail:` word,
/// not in `list` yet.
fn parseNamed(
    arena: Allocator,
    list: *std.ArrayList(Named),
    noun: Noun,
    word: []const u8,
    rest: *std.mem.TokenIterator(u8, .any),
    diag: *Diagnostic,
    line_no: usize,
) ParseError!void {
    const shape = switch (noun) {
        .admin => "an admin is ssh:<fingerprint> or mail:<email>",
        .relayer => "a relayer is ssh:<fingerprint> or mail:<email>",
    };
    if (rest.next() != null) return fail(diag, line_no, switch (noun) {
        .admin => "one admin per line",
        .relayer => "one relayer per line",
    });
    const colon = std.mem.findScalar(u8, word, ':') orelse return fail(diag, line_no, shape);
    const named: Named = .{ .type = word[0..colon], .value = word[colon + 1 ..] };
    if (std.mem.eql(u8, named.type, "ssh")) {
        if (!registry.validFingerprint(named.value))
            return fail(diag, line_no, "not a key fingerprint: SHA256:<base64>");
    } else if (std.mem.eql(u8, named.type, "mail")) {
        if (!registry.validEmail(named.value)) return fail(diag, line_no, "not an email");
    } else return fail(diag, line_no, shape);
    for (list.items) |n| if (std.mem.eql(u8, n.type, named.type) and
        std.ascii.eqlIgnoreCase(n.value, named.value))
        return fail(diag, line_no, switch (noun) {
            .admin => "the admin is listed twice",
            .relayer => "the relayer is listed twice",
        });
    try list.append(arena, named);
}

fn fail(diag: *Diagnostic, line: usize, message: []const u8) error{InvalidPolicy} {
    diag.* = .{ .line = line, .message = message };
    return error.InvalidPolicy;
}

/// A trailer key as git-interpret-trailers takes it: letters, digits and
/// `-`.
fn validKey(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

/// The policy a new repository or registry starts with: its admins, and
/// the defaults spelled out so they can be edited.
pub fn initialText(arena: Allocator, admins: []const Admin) Allocator.Error![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    w.writeAll(
        \\# issuez-host policy. A role's first rule replaces its defaults.
        \\# "relay ssh:<fingerprint>" names a mirror's key that may push
        \\# commits by other authors.
        \\
    ) catch return error.OutOfMemory;
    for (admins) |a| w.print("admin {s}:{s}\n", .{ a.type, a.value }) catch
        return error.OutOfMemory;
    w.print("\n{s}", .{defaults}) catch return error.OutOfMemory;
    return aw.written();
}

/// The policy at `refs/meta/public-policy`; the defaults when there is none.
pub fn load(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    diag: *Diagnostic,
) (B.Error || tree_file.Error || ParseError)!Policy {
    const text = try tree_file.readAtRef(B, backend, arena, ref, file) orelse
        return Policy.default(arena);
    return Policy.parse(arena, text, diag);
}

// ── Tests ────────────────────────────────────────────────────────────────

const testing = std.testing;

fn parseOk(arena: Allocator, text: []const u8) !Policy {
    var diag: Diagnostic = .{};
    return Policy.parse(arena, text, &diag) catch |e| {
        std.debug.print("line {d}: {s}\n", .{ diag.line, diag.message });
        return e;
    };
}

fn expectInvalid(text: []const u8, line: usize, message: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var diag: Diagnostic = .{};
    try testing.expectError(
        error.InvalidPolicy,
        Policy.parse(arena_state.allocator(), text, &diag),
    );
    try testing.expectEqual(line, diag.line);
    try testing.expectEqualStrings(message, diag.message);
}

fn field(key: []const u8) Action {
    return .{ .field = key };
}

test "the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const p = try Policy.default(arena_state.allocator());
    try testing.expectEqual(0, p.admins.len);

    try testing.expect(p.allows(.anonymous, .register, false));
    try testing.expect(p.allows(.anonymous, .attachments, true));
    try testing.expect(!p.allows(.anonymous, .comment, false));

    try testing.expect(p.allows(.user, .create, false));
    try testing.expect(p.allows(.user, .comment, false));
    try testing.expect(p.allows(.user, .react, false));
    try testing.expect(p.allows(.user, .description, true));
    try testing.expect(!p.allows(.user, .description, false));
    try testing.expect(p.allows(.user, field("state"), true));
    try testing.expect(!p.allows(.user, field("State"), false));
    try testing.expect(!p.allows(.user, field("Labels"), true));
    try testing.expect(p.allows(.user, .attachments, false));
    try testing.expect(!p.allows(.user, .locked, true));
    try testing.expect(!p.allows(.user, .moderate, true));
    try testing.expect(!p.allows(.user, .register, false));

    const admin_actions = [_]Action{
        .create, .purge, .refs, .numbers, field("Labels"), .locked, .moderate,
    };
    for (admin_actions) |a| try testing.expect(p.allows(.admin, a, false));
}

test "a role's rules replace its defaults, deny wins" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const p = try parseOk(arena_state.allocator(),
        \\# closed signups, users may label their own issues
        \\anonymous deny register
        \\user allow create comment own:field:*
        \\user deny field:X-Locked
        \\
    );
    try testing.expect(!p.allows(.anonymous, .register, false));
    try testing.expect(p.allows(.user, field("Labels"), true));
    try testing.expect(!p.allows(.user, field("Labels"), false));
    try testing.expect(!p.allows(.user, field("x-locked"), true));
    try testing.expect(!p.allows(.user, .react, false));
    // The admin role kept its default.
    try testing.expect(p.allows(.admin, .purge, false));
}

test "admins by key or by email" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const p = try parseOk(arena_state.allocator(),
        \\admin mail:Carol@Example.org
        \\admin ssh:SHA256:Kd82
        \\
    );
    try testing.expectEqual(2, p.admins.len);
    try testing.expect(p.isAdmin("SHA256:other", &.{ "x@y.org", "carol@example.ORG" }));
    try testing.expect(p.isAdmin("SHA256:Kd82", &.{}));
    try testing.expect(!p.isAdmin("SHA256:kd82", &.{"x@y.org"}));
}

test "invalid policies say which line and why" {
    try expectInvalid("boss allow all\n", 1, "not a role: anonymous, user or admin");
    try expectInvalid("user\n", 1, "expected more words");
    try expectInvalid("user permit create\n", 1, "expected allow or deny");
    try expectInvalid("user allow\n", 1, "expected actions");
    try expectInvalid("user allow create\nuser allow shout\n", 2, "not an action: shout");
    try expectInvalid("user allow field:\n", 1, "not an action: field:");
    try expectInvalid("user allow field:A_B\n", 1, "not an action: field:A_B");
    try expectInvalid("user allow own:create\n", 1, "create has no own: form");
    try expectInvalid("user allow register\n", 1, only_anonymous);
    try expectInvalid("anonymous allow create\n", 1, only_anonymous);
    try expectInvalid("anonymous allow all\n", 1, only_anonymous);
    try expectInvalid("admin carol\n", 1, "an admin is ssh:<fingerprint> or mail:<email>");
    try expectInvalid("admin github:carol\n", 1, "an admin is ssh:<fingerprint> or mail:<email>");
    try expectInvalid("admin mail:*@x.org\n", 1, "not an email");
    try expectInvalid("admin ssh:MD5:x\n", 1, "not a key fingerprint: SHA256:<base64>");
    try expectInvalid("admin mail:a@x.org b\n", 1, "one admin per line");
    try expectInvalid("admin mail:a@x.org\nadmin mail:A@x.org\n", 2, "the admin is listed twice");
    try expectInvalid("relay\n", 1, "expected more words");
    try expectInvalid("relay mirror\n", 1, "a relayer is ssh:<fingerprint> or mail:<email>");
    try expectInvalid("relay allow all\n", 1, "one relayer per line");
    try expectInvalid("relay mail:*@x.org\n", 1, "not an email");
    try expectInvalid("relay ssh:MD5:x\n", 1, "not a key fingerprint: SHA256:<base64>");
    try expectInvalid("relay ssh:SHA256:a\nrelay ssh:SHA256:a\n", 2, "the relayer is listed twice");
}

test "the initial policy parses to its admins and the defaults" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try initialText(arena, &.{.{ .type = "mail", .value = "carol@example.org" }});
    try testing.expectEqualStrings(
        \\# issuez-host policy. A role's first rule replaces its defaults.
        \\# "relay ssh:<fingerprint>" names a mirror's key that may push
        \\# commits by other authors.
        \\admin mail:carol@example.org
        \\
        \\anonymous allow register attachments
        \\user allow create comment react attachments
        \\user allow own:description own:field:Title own:field:State
        \\admin allow all
        \\
    , text);
    const p = try parseOk(arena, text);
    const d = try Policy.default(arena);
    try testing.expectEqual(d.rules.len, p.rules.len);
    try testing.expect(p.isAdmin("SHA256:x", &.{"carol@example.org"}));
    try testing.expectEqual(0, p.relayers.len);
}

test "relayers by key or by email, and nobody by default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const p = try parseOk(arena,
        \\relay ssh:SHA256:Mx31
        \\relay mail:Mirror@Example.org
        \\admin ssh:SHA256:Mx31
        \\
    );
    try testing.expectEqual(2, p.relayers.len);
    try testing.expect(p.isRelayer("SHA256:Mx31", &.{}));
    try testing.expect(p.isRelayer("SHA256:other", &.{"mirror@example.ORG"}));
    try testing.expect(!p.isRelayer("SHA256:other", &.{"carol@example.org"}));
    // A relayer is no admin, nor an admin a relayer: each by its own lines.
    try testing.expect(p.isAdmin("SHA256:Mx31", &.{}));
    try testing.expect(!p.isAdmin("SHA256:other", &.{"mirror@example.org"}));
    // relay lines are no role's rules: the defaults stay.
    try testing.expect(p.allows(.user, .create, false));
    try testing.expectEqual(0, (try Policy.default(arena)).relayers.len);
    const admins_only = try parseOk(arena, "admin ssh:SHA256:Kd82\nadmin allow all\n");
    try testing.expect(!admins_only.isRelayer("SHA256:Kd82", &.{}));
}

test load {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const GitSim = @import("issuez").backend.GitSim;
    var world: GitSim.World = .{ .clones = &.{.{ .name = "served" }} };
    var sim = try GitSim.init(arena, &world, 0);
    var diag: Diagnostic = .{};

    const none = try load(GitSim, &sim, arena, &diag);
    try testing.expectEqual(0, none.admins.len);
    try testing.expect(none.allows(.user, .create, false));

    // A policy commit, written as an admin's push would leave it.
    const store = @import("registry_store.zig").Store(GitSim).init(&sim);
    const snap = try store.load(arena, &diag);
    const oid = try store.commit(arena, snap, &.{.{
        .name = file,
        .data = "admin mail:carol@example.org\nuser allow comment\n",
    }}, "Policy");
    try sim.updateRefs(&.{.{ .name = ref, .op = .{ .create = oid } }});

    const p = try load(GitSim, &sim, arena, &diag);
    try testing.expectEqual(1, p.admins.len);
    try testing.expect(!p.allows(.user, .create, false));
    try testing.expect(p.allows(.user, .comment, false));
}
