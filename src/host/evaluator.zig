//! The policy over a push: what each pushed commit does, as policy
//! actions, and whether the pusher's role may do it.
//!
//! It reads `push_check`'s verdicts, from a check with `--authors enforce`,
//! or `warn` for a relayer (`pushCheckPolicy`). A merge by sync's identity
//! that the check didn't flag adds nothing, so it is skipped. Any other
//! merge, a person's (upstream's merge is written so) or a relayed one, is
//! judged by what it changes: the fields it sets to something other than
//! what its parents resolve to (`push_check.mergeChanges`), its events and
//! its text. Restating the resolved values is no change.
//!
//! What a commit does:
//! - a root: `create`, and its fields;
//! - `X-Event: description-edit`: `description`;
//! - `X-Event: reaction`: `react`;
//! - `X-Event: comment-edit|comment-delete|comment-restore`: `comment` for
//!   the pusher's own comment, `moderate` for someone else's;
//! - text that is a comment (format.md §2): `comment`;
//! - each field trailer: `field:<Key>`; `X-Attachment` and
//!   `X-Attachment-Removed`: `attachments`. `X-Number` is none: it does
//!   nothing (format.md §3), so older clients can still push it. A
//!   `Provider-ID` naming this server is the format check's to refuse;
//!   a forge's is `field:Provider-ID`;
//! - any commit to an issue locked at its old tip: `locked` too.
//!
//! Ref updates: a rewrite or a delete of an issue is `purge`, as is a
//! tombstone; milestones are `milestones`, attachment refs `attachments`,
//! and mirror states (`refs/issuez-mirror/*`) and refs outside the issue
//! namespaces `refs`. `refs/meta/public-policy` is the admins' alone,
//! whatever the rules say.
//!
//! The owner of an issue is the ID that holds its root's author email now.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const object = issuez.backend.object;
const Oid = object.Oid;
const trailers = issuez.format.trailers;
const push_check = issuez.push_check;
const issue_model = issuez.model.issue;
const policy_mod = @import("policy.zig");
const Policy = policy_mod.Policy;
const Action = policy_mod.Action;
const Role = policy_mod.Role;
const registry_mod = @import("registry.zig");

pub const Pusher = struct {
    role: Role,
    id: registry_mod.Id,
    registry: *const registry_mod.Registry,

    fn owns(p: Pusher, email: []const u8) bool {
        return p.registry.emailBelongsTo(email, p.id);
    }
};

pub const Denial = struct {
    ref: []const u8,
    /// Null for what the ref update itself does.
    commit: ?Oid = null,
    action: Action,
    message: []const u8,
};

/// What the format check enforces for a pusher: every new commit theirs,
/// unless the policy names them a relayer (`relay`), whose commits may be
/// anyone's (flagged, not refused); purges as the policy allows them; and
/// this server's numbers (`host`, null when it gives none) its own.
pub fn pushCheckPolicy(
    policy: Policy,
    role: Role,
    emails: []const []const u8,
    relayer: bool,
    host: ?issuez.format.host_repository.HostRepository,
) push_check.Policy {
    return .{
        .pusher_emails = emails,
        // Under warn, a relayed commit's foreign author is only flagged,
        // and a merge that adds something stays flagged for `evaluate`.
        .author_policy = if (relayer) .warn else .enforce,
        .allow_purge = policy.allows(role, .purge, false),
        .host_repository = host,
    };
}

pub fn evaluate(
    comptime B: type,
    backend: *B,
    arena: Allocator,
    policy: Policy,
    pusher: Pusher,
    verdicts: []const push_check.Verdict,
) (B.Error || Allocator.Error || issuez.Repo(B).LoadError)![]const Denial {
    var run: Run(B) = .{
        .backend = backend,
        .arena = arena,
        .policy = policy,
        .pusher = pusher,
        .verdicts = verdicts,
    };
    for (verdicts) |v| try run.verdict(v);
    return run.denials.items;
}

fn Run(comptime B: type) type {
    return struct {
        backend: *B,
        arena: Allocator,
        policy: Policy,
        pusher: Pusher,
        verdicts: []const push_check.Verdict,
        denials: std.ArrayList(Denial) = .empty,

        const Self = @This();
        const Error = B.Error || Allocator.Error || issuez.Repo(B).LoadError;

        fn verdict(r: *Self, v: push_check.Verdict) Error!void {
            const ref = v.update.ref;
            switch (v.kind) {
                .invalid => {}, // push_check refuses it
                .other => if (std.mem.eql(u8, ref, policy_mod.ref)) {
                    if (r.pusher.role != .admin) try r.denials.append(r.arena, .{
                        .ref = ref,
                        .action = .refs,
                        .message = "only admins may push the policy",
                    });
                } else try r.check(ref, null, .refs, false),
                .tombstone => try r.check(ref, null, .purge, false),
                .milestone => try r.check(ref, null, .milestones, false),
                .attachments => try r.check(ref, null, .attachments, try r.ownsIssue(v.id, null)),
                // A mirror's state: the mirror is an admin, as a rule.
                .mirror_state => try r.check(ref, null, .refs, false),
                .issue => try r.issue(v),
            }
        }

        fn issue(r: *Self, v: push_check.Verdict) Error!void {
            const ref = v.update.ref;
            if (v.action == .delete or v.action == .rewrite) {
                try r.check(ref, null, .purge, false);
                if (v.action == .delete) return;
            }
            const owner = try r.ownsIssue(v.id, v.issue);
            // The new tip's history, for merges: loaded once, when needed.
            var history: ?[]const issue_model.CommitInput = null;
            for (v.new_commits) |c| {
                if (c.parents.len > 1) {
                    if (isSyncMerge(c) and !flagged(v, c.oid)) continue;
                    if (history == null) {
                        const repo = issuez.Repo(B).init(r.backend);
                        history = try repo.loadCommits(r.arena, v.update.new.?);
                    }
                    const changed = try push_check.mergeChanges(r.arena, c, v.id, history.?);
                    const acts = try r.actions(c, changed);
                    if (acts.len == 0) continue;
                    if (v.touches_locked) try r.check(ref, c.oid, .locked, owner);
                    for (acts) |a| try r.check(ref, c.oid, a, owner);
                    continue;
                }
                if (v.touches_locked) try r.check(ref, c.oid, .locked, owner);
                for (try r.actions(c, null)) |a| try r.check(ref, c.oid, a, owner);
            }
        }

        /// What one commit does. For a merge, `changed` is the trailers
        /// that change something (null: it can't be resolved, so all).
        fn actions(
            r: *Self,
            c: issue_model.CommitInput,
            changed: ?[]const trailers.Trailer,
        ) Error![]const Action {
            var out: std.ArrayList(Action) = .empty;
            const block = try trailers.parse(r.arena, c.message, .{});
            if (c.parents.len == 0) try out.append(r.arena, .create);
            const merge = c.parents.len > 1;

            var sets = false;
            const setting = if (merge) changed orelse block.trailers else block.trailers;
            for (setting) |t| if (keyAction(t.key)) |a| {
                sets = true;
                try appendOnce(r.arena, &out, a);
            };

            if (trailers.lastValue(block, "X-Event")) |event| {
                if (std.mem.eql(u8, event, "description-edit")) {
                    try out.append(r.arena, .description);
                } else if (std.mem.eql(u8, event, "reaction")) {
                    try out.append(r.arena, .react);
                } else if (std.mem.startsWith(u8, event, "comment-")) {
                    const target = trailers.lastValue(block, "X-Comment") orelse "";
                    const own = try r.authorsCommit(target);
                    try out.append(r.arena, if (own) .comment else .moderate);
                }
            } else if (merge) {
                // A reader shows a merge's text as a comment (format.md §2).
                if (try mergeHasText(r.arena, c.message, block)) try out.append(r.arena, .comment);
            } else if (c.parents.len > 0 and try isComment(r.arena, c.message, block, sets)) {
                try out.append(r.arena, .comment);
            }
            return out.items;
        }

        /// Did the pusher author the commit `hex` names?
        fn authorsCommit(r: *Self, hex: []const u8) Error!bool {
            const format = r.backend.objectFormat();
            const oid = Oid.parseHex(format, hex) catch return false;
            const obj = try r.backend.readObject(r.arena, oid) orelse return false;
            if (obj.kind != .commit) return false;
            const c = object.Commit.parse(r.arena, format, obj.data) catch return false;
            return r.pusher.owns(c.author.email);
        }

        /// Does the pusher own the issue? From the push when it has the
        /// issue, else from the repository.
        fn ownsIssue(r: *Self, id: []const u8, pushed: ?issue_model.Issue) Error!bool {
            if (pushed) |i| return r.pusher.owns(i.author.email);
            for (r.verdicts) |v| if (v.kind == .issue and std.mem.eql(u8, v.id, id)) {
                if (v.issue) |i| return r.pusher.owns(i.author.email);
            };
            const repo = issuez.Repo(B).init(r.backend);
            const found = try repo.find(r.arena, id) orelse return false;
            return r.pusher.owns(found.author.email);
        }

        fn check(r: *Self, ref: []const u8, commit: ?Oid, action: Action, owner: bool) Error!void {
            if (r.policy.allows(r.pusher.role, action, owner)) return;
            for (r.denials.items) |d| {
                const same_commit = if (d.commit) |dc|
                    commit != null and dc.eql(commit.?)
                else
                    commit == null;
                if (same_commit and std.mem.eql(u8, d.ref, ref) and sameAction(d.action, action))
                    return;
            }
            const whose = if (owner) "" else " on someone else's issue";
            try r.denials.append(r.arena, .{
                .ref = ref,
                .commit = commit,
                .action = action,
                .message = try std.fmt.allocPrint(
                    r.arena,
                    "the policy doesn't let {s} do {f}{s}",
                    .{ roleName(r.pusher.role), action, if (ownable(action)) whose else "" },
                ),
            });
        }
    };
}

/// Written by sync's merge identity (format.md §4). The identity alone
/// proves nothing: the check flags such a merge when it adds something.
fn isSyncMerge(c: issue_model.CommitInput) bool {
    return std.mem.eql(u8, c.author.email, issuez.sync.merge_identity_email);
}

/// Did the format check flag commit `oid`'s author, or every merge of the
/// update (its merge budget ran out)?
fn flagged(v: push_check.Verdict, oid: Oid) bool {
    for (v.problems) |p| {
        if (p.kind != .author_mismatch) continue;
        if (p.commit == null or p.commit.?.eql(oid)) return true;
    }
    return false;
}

/// A merge's text: a body under its subject, or `X-Message: comment`.
fn mergeHasText(arena: Allocator, message: []const u8, block: trailers.Block) !bool {
    if (trailers.lastValue(block, "X-Message")) |v|
        if (std.ascii.eqlIgnoreCase(v, "comment")) return true;
    const text = try trailers.textLines(arena, try trailers.bodyLines(arena, message), .{});
    for (text) |line| if (std.mem.trim(u8, line, " \t\r").len > 0) return true;
    return false;
}

/// The action a trailer key stands for; null for the format's own keys,
/// which describe the commit (events, provenance, the format version).
fn keyAction(key: []const u8) ?Action {
    const skip = [_][]const u8{ "Format-Version", "X-Event", "X-Comment" } ++
        issue_model.per_commit_keys;
    for (skip) |k| if (std.ascii.eqlIgnoreCase(k, key)) return null;
    // Obsolete: ignored when read (format.md §3).
    if (std.ascii.eqlIgnoreCase(key, "X-Number")) return null;
    if (std.ascii.eqlIgnoreCase(key, issuez.format.attachment.add_key) or
        std.ascii.eqlIgnoreCase(key, issuez.format.attachment.remove_key))
        return .attachments;
    return .{ .field = key };
}

/// format.md §2: the text is a comment unless the commit sets something
/// (fields, attachments, a number) and its only text is the subject,
/// without `X-Message: comment`.
fn isComment(
    arena: Allocator,
    message: []const u8,
    block: trailers.Block,
    sets_something: bool,
) Allocator.Error!bool {
    if (trailers.lastValue(block, "X-Message")) |v|
        if (std.ascii.eqlIgnoreCase(v, "comment")) return true;
    if (!sets_something) return (try trailers.subject(arena, message)).len > 0;
    const text = try trailers.textLines(arena, try trailers.bodyLines(arena, message), .{});
    for (text) |line| if (std.mem.trim(u8, line, " \t\r").len > 0) return true;
    return false;
}

fn appendOnce(arena: Allocator, list: *std.ArrayList(Action), a: Action) Allocator.Error!void {
    for (list.items) |x| if (sameAction(x, a)) return;
    try list.append(arena, a);
}

fn sameAction(a: Action, b: Action) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    if (a != .field) return true;
    return std.ascii.eqlIgnoreCase(a.field orelse "*", b.field orelse "*");
}

fn ownable(a: Action) bool {
    return switch (a) {
        .comment, .react, .moderate, .description, .field, .locked, .attachments => true,
        else => false,
    };
}

fn roleName(role: Role) []const u8 {
    return switch (role) {
        .anonymous => "anonymous users",
        .user => "users",
        .admin => "admins",
    };
}

// ── Tests ────────────────────────────────────────────────────────────────
//
// Raw commits on the simulator, the real push check, then the evaluator.
// Alice (ID 1) owns the issue, Bob (ID 2) is another user, Carol (ID 3) is
// the admin the policy names, and an unlisted key is anonymous.

const testing = std.testing;
const GitSim = issuez.backend.GitSim;

const issue_id = "11111111-1111-4111-8111-111111111111";
const issue_ref = "refs/issues/" ++ issue_id;
const other_id = "22222222-2222-4222-8222-222222222222";

const alice = "alice@example.org";
const bob = "bob@example.org";
const carol = "carol@example.org";

const Fx = struct {
    arena_state: std.heap.ArenaAllocator,
    world: GitSim.World,
    sim: GitSim,
    reg: registry_mod.Registry,
    policy: Policy,
    clock: i64 = 1_700_000_000,
    /// Problems the format check found in the last push that refuse it,
    /// for the tests whose pushes must be valid.
    problems: []const u8 = "",
    /// Pushes are a relayer's: other authors' commits are flagged only.
    relay: bool = false,

    fn init(fx: *Fx, policy_text: []const u8) !void {
        fx.arena_state = .init(testing.allocator);
        const arena = fx.arena_state.allocator();
        fx.world = .{ .clones = &.{.{ .name = "served" }} };
        fx.sim = try GitSim.init(arena, &fx.world, 0);
        fx.reg = .init(arena);
        _ = try fx.reg.createId("SHA256:alice", alice);
        _ = try fx.reg.createId("SHA256:bob", bob);
        _ = try fx.reg.createId("SHA256:carol", carol);
        var diag: policy_mod.Diagnostic = .{};
        const text = try std.fmt.allocPrint(arena, "admin mail:{s}\n{s}", .{ carol, policy_text });
        fx.policy = try Policy.parse(arena, text, &diag);
        fx.clock = 1_700_000_000;
        fx.relay = false;
        fx.problems = "";
    }

    fn deinit(fx: *Fx) void {
        fx.arena_state.deinit();
    }

    fn commit(fx: *Fx, parent: ?Oid, email: []const u8, message: []const u8) !Oid {
        const arena = fx.arena_state.allocator();
        const parents: []const Oid = if (parent) |p| try arena.dupe(Oid, &.{p}) else &.{};
        return fx.merge(parents, email, message);
    }

    /// A commit on `parents`, a merge when there are two.
    fn merge(fx: *Fx, parents_in: []const Oid, email: []const u8, message: []const u8) !Oid {
        const arena = fx.arena_state.allocator();
        const tree = try fx.sim.writeObject(.tree, "");
        fx.clock += 60;
        const sig: object.Signature = .{
            .name = email,
            .email = email,
            .time = fx.clock,
            .tz_offset_minutes = 0,
        };
        const parents = try arena.dupe(Oid, parents_in);
        const c: object.Commit = .{
            .tree = tree,
            .parents = parents,
            .author = sig,
            .committer = sig,
            .message = message,
        };
        return fx.sim.writeObject(.commit, try c.serializeAlloc(arena));
    }

    fn setRef(fx: *Fx, ref: []const u8, oid: Oid) !void {
        const old = try fx.sim.resolveRef(ref);
        try fx.sim.updateRefs(&.{.{
            .name = ref,
            .op = if (old) |o| .{ .update = .{ .new = oid, .old = o } } else .{ .create = oid },
        }});
    }

    /// Alice's issue, in the repository.
    fn aliceIssue(fx: *Fx) !Oid {
        const msg = "Crash\n\nIt crashes.\n\nState: open\nFormat-Version: 1\n";
        const root = try fx.commit(null, alice, msg);
        try fx.setRef(issue_ref, root);
        return root;
    }

    /// What `email`'s push of `ref` from its tip to `new` gets denied.
    fn push(fx: *Fx, email: []const u8, ref: []const u8, new: ?Oid) ![]const Denial {
        return fx.pushAs(email, null, ref, new);
    }

    fn pushAs(
        fx: *Fx,
        email: []const u8,
        role_override: ?Role,
        ref: []const u8,
        new: ?Oid,
    ) ![]const Denial {
        const arena = fx.arena_state.allocator();
        const owner = fx.reg.ownerOfEmail(email);
        const id: registry_mod.Id = if (owner) |o| o.id else .anonymous;
        const fp = if (owner) |o| (try fx.reg.keysOf(arena, o.id))[0].value else "SHA256:anon";
        const role: Role = role_override orelse if (id == .anonymous)
            .anonymous
        else if (fx.policy.isAdmin(fp, &.{email}))
            .admin
        else
            .user;
        const updates = [_]push_check.Update{.{
            .ref = ref,
            .old = try fx.sim.resolveRef(ref),
            .new = new,
        }};
        const verdicts = try issuez.PushCheck(GitSim).init(&fx.sim).check(
            arena,
            &updates,
            pushCheckPolicy(fx.policy, role, &.{email}, fx.relay, .{
                .hostname = "issues.example.org",
                .repo = "p",
            }),
        );
        var aw: std.Io.Writer.Allocating = .init(arena);
        for (verdicts) |v| for (v.problems) |p| if (p.rejects)
            try aw.writer.print("{s}; ", .{p.message});
        fx.problems = aw.written();
        const pusher: Pusher = .{ .role = role, .id = id, .registry = &fx.reg };
        return evaluate(GitSim, &fx.sim, arena, fx.policy, pusher, verdicts);
    }

    /// The format check accepted the push, and the policy denied `want`.
    fn expectDenied(fx: *Fx, want: []const u8, denials: []const Denial) !void {
        try testing.expectEqualStrings("", fx.problems);
        try testing.expectEqualStrings(want, try actionsOf(fx.arena_state.allocator(), denials));
    }
};

/// The denials' actions, formatted and joined with spaces.
fn actionsOf(arena: Allocator, denials: []const Denial) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    for (denials, 0..) |d, i|
        try aw.writer.print("{s}{f}", .{ if (i > 0) " " else "", d.action });
    return aw.written();
}

test "create: users may, with the fields the defaults allow on their own issue" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const ok = try fx.commit(null, bob, "Idea\n\nState: open\nFormat-Version: 1\n");
    try fx.expectDenied("", try fx.push(bob, issue_ref, ok));

    const labeled_msg = "Idea\n\nState: open\nLabels: bug\nFormat-Version: 1\n";
    const labeled = try fx.commit(null, bob, labeled_msg);
    try fx.expectDenied("field:Labels", try fx.push(bob, issue_ref, labeled));
    const by_carol = try fx.commit(null, carol, labeled_msg);
    try fx.expectDenied("", try fx.push(carol, issue_ref, by_carol));
    const eve = "eve@example.org";
    const by_eve = try fx.commit(null, eve, "Idea\n\nState: open\nFormat-Version: 1\n");
    try fx.expectDenied("create field:State", try fx.push(eve, issue_ref, by_eve));
}

test "comment: anyone with an ID, on any issue" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const c = try fx.commit(root, bob, "Same here on Linux.\n");
    try fx.expectDenied("", try fx.push(bob, issue_ref, c));
    const eve = "eve@example.org";
    const by_eve = try fx.commit(root, eve, "Same here on Linux.\n");
    try fx.expectDenied("comment", try fx.push(eve, issue_ref, by_eve));
}

test "fields: the owner may close, others may not" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const by_alice = try fx.commit(root, alice, "Close issue\n\nState: closed\n");
    try fx.expectDenied("", try fx.push(alice, issue_ref, by_alice));
    const by_bob = try fx.commit(root, bob, "Close issue\n\nState: closed\n");
    const denials = try fx.push(bob, issue_ref, by_bob);
    try fx.expectDenied("field:State", denials);
    try testing.expectEqualStrings(
        "the policy doesn't let users do field:State on someone else's issue",
        denials[0].message,
    );
    const by_carol = try fx.commit(root, carol, "Close issue\n\nState: closed\n");
    try fx.expectDenied("", try fx.push(carol, issue_ref, by_carol));

    // A comment that closes is both.
    const both = try fx.commit(root, bob, "Fixed.\n\nState: closed\nX-Message: comment\n");
    try fx.expectDenied("field:State", try fx.push(bob, issue_ref, both));
}

test "description: the owner's" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const msg = "Edit description\n\nNew text.\n\nX-Event: description-edit\n";
    try fx.expectDenied("", try fx.push(alice, issue_ref, try fx.commit(root, alice, msg)));
    try fx.expectDenied("description", try fx.push(bob, issue_ref, try fx.commit(root, bob, msg)));
}

test "react: any user" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const r = try fx.commit(root, bob, "React :+1:\n\nX-Event: reaction\nX-Reaction: +:+1:\n");
    try fx.expectDenied("", try fx.push(bob, issue_ref, r));
}

test "comment events: one's own is comment, someone else's is moderate" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const c = try fx.commit(root, bob, "Same here.\n");
    try fx.setRef(issue_ref, c);
    const arena = fx.arena_state.allocator();
    const del = try std.fmt.allocPrint(
        arena,
        "Delete comment\n\nX-Event: comment-delete\nX-Comment: {f}\n",
        .{c},
    );
    try fx.expectDenied("", try fx.push(bob, issue_ref, try fx.commit(c, bob, del)));
    try fx.expectDenied("moderate", try fx.push(alice, issue_ref, try fx.commit(c, alice, del)));
    try fx.expectDenied("", try fx.push(carol, issue_ref, try fx.commit(c, carol, del)));
}

test "locked: comments on a locked issue need locked" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const by_alice = try fx.commit(root, alice, "Lock issue\n\nX-Locked: true\n");
    try fx.expectDenied("field:X-Locked", try fx.push(alice, issue_ref, by_alice));
    const lock = try fx.commit(root, carol, "Lock issue\n\nX-Locked: true\n");
    try fx.expectDenied("", try fx.push(carol, issue_ref, lock));
    try fx.setRef(issue_ref, lock);
    const c = try fx.commit(lock, bob, "Still broken.\n");
    try fx.expectDenied("locked", try fx.push(bob, issue_ref, c));
    const by_carol = try fx.commit(lock, carol, "Still broken.\n");
    try fx.expectDenied("", try fx.push(carol, issue_ref, by_carol));
}

test "attachments: users by default, as the policy says" {
    const sha = "4f" ++ ("0123456789abcdef" ++ "0123456789abcdef") ++
        ("0123456789abcdef" ++ "0123456789abcd");
    const msg = "Screenshot\n\nX-Attachment: 5b0c4e0e-2b8a-4f5e-9d39-6c1c1f0f2a77 " ++
        "image/png 45 sha256:" ++ sha ++ " shot.png\n";

    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    // On someone else's issue too.
    try fx.expectDenied("", try fx.push(bob, issue_ref, try fx.commit(root, bob, msg)));

    var closed: Fx = undefined;
    try closed.init("user allow create comment\n");
    defer closed.deinit();
    const root2 = try closed.aliceIssue();
    const c = try closed.commit(root2, alice, msg);
    try closed.expectDenied("attachments", try closed.push(alice, issue_ref, c));
}

test "refs outside the issues, and the policy ref" {
    var fx: Fx = undefined;
    try fx.init("user allow comment refs\n");
    defer fx.deinit();
    const c = try fx.commit(null, bob, "code\n");
    try fx.expectDenied("", try fx.push(bob, "refs/heads/main", c));
    try fx.expectDenied("refs", try fx.push(bob, policy_mod.ref, c));
    try fx.expectDenied("", try fx.push(carol, policy_mod.ref, c));

    var fx2: Fx = undefined;
    try fx2.init("");
    defer fx2.deinit();
    const c2 = try fx2.commit(null, bob, "code\n");
    try fx2.expectDenied("refs", try fx2.push(bob, "refs/heads/main", c2));
}

test "milestones and tombstones: admins" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const milestone = "v1\n\nName: v1\nFormat-Version: 1\n";
    const m_ref = "refs/milestones/" ++ other_id;
    try fx.expectDenied("milestones", try fx.push(bob, m_ref, try fx.commit(null, bob, milestone)));
    try fx.expectDenied("", try fx.push(carol, m_ref, try fx.commit(null, carol, milestone)));
    // The format check refuses this tombstone too: it purges nothing.
    const t = try fx.commit(null, bob, "Purge\n");
    const denials = try fx.push(bob, "refs/issuez-purged/" ++ other_id, t);
    try testing.expectEqualStrings("purge", try actionsOf(fx.arena_state.allocator(), denials));
}

test "merges: restating what the parents resolve to is no change, anything else is" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const tip = try fx.commit(root, alice, "Ping.\n");
    try fx.setRef(issue_ref, tip);
    const parents = [_]Oid{ tip, root };
    // As upstream's merge writes it, by Bob on Alice's issue: it restates
    // the resolved state.
    const upstream = "Merge issue from origin\n\nState: open\n";
    try fx.expectDenied("", try fx.push(bob, issue_ref, try fx.merge(&parents, bob, upstream)));
    // A merge that changes something is judged like any commit.
    const labels = "Merge issue from origin\n\nState: open\nLabels: urgent\n";
    const labeled = try fx.merge(&parents, bob, labels);
    try fx.expectDenied("field:Labels", try fx.push(bob, issue_ref, labeled));
    const closes = try fx.merge(&parents, bob, "Merge issue from origin\n\nState: closed\n");
    try fx.expectDenied("field:State", try fx.push(bob, issue_ref, closes));
    const own_close = try fx.merge(&parents, alice, "Merge issue from origin\n\nState: closed\n");
    try fx.expectDenied("", try fx.push(alice, issue_ref, own_close));
    // Its events and its text count too.
    const arena = fx.arena_state.allocator();
    const del = try std.fmt.allocPrint(
        arena,
        "Merge issue from origin\n\nX-Event: comment-delete\nX-Comment: {f}\n",
        .{tip},
    );
    try fx.expectDenied("moderate", try fx.push(bob, issue_ref, try fx.merge(&parents, bob, del)));
    const text = "Merge issue from origin\n\nSee also #3.\n\nState: open\n";
    const commented = try fx.merge(&parents, bob, text);
    try fx.expectDenied("", try fx.push(bob, issue_ref, commented));
    var diag: policy_mod.Diagnostic = .{};
    fx.policy = try Policy.parse(arena, "user allow create\n", &diag);
    try fx.expectDenied("comment", try fx.push(bob, issue_ref, commented));
}

test "relayed: others' commits pass the format check, and the policy is the relayer's" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    fx.relay = true;
    const root = try fx.aliceIssue();
    // Bob, a user, relays Alice's comment and her label: her issue, but
    // not his, so the label is refused.
    const comment = try fx.commit(root, alice, "Still crashes.\n");
    try fx.expectDenied("", try fx.push(bob, issue_ref, comment));
    const label = try fx.commit(root, alice, "Label\n\nLabels: bug\n");
    try fx.expectDenied("field:Labels", try fx.push(bob, issue_ref, label));
    // A relayed merge by sync's identity: skipped when it adds nothing,
    // judged when the check flags it.
    const merge_email = issuez.sync.merge_identity_email;
    const parents = [_]Oid{ comment, root };
    const plain = try fx.merge(&parents, merge_email, "Merge issue from origin\n\nState: open\n");
    try fx.setRef(issue_ref, comment);
    try fx.expectDenied("", try fx.push(bob, issue_ref, plain));
    const hidden = "Merge issue from origin\n\nState: open\nLabels: bug\n";
    const sneaky = try fx.merge(&parents, merge_email, hidden);
    try fx.expectDenied("field:Labels", try fx.push(bob, issue_ref, sneaky));
}

test "purges and the server's numbers follow into the format check" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const p = try Policy.default(arena_state.allocator());
    const host: issuez.format.host_repository.HostRepository = .{
        .hostname = "issues.example.org",
        .repo = "p",
    };
    const user = pushCheckPolicy(p, .user, &.{bob}, false, host);
    try testing.expect(!user.allow_purge);
    try testing.expect(user.host_repository.?.eql(host));
    try testing.expectEqual(push_check.AuthorPolicy.enforce, user.author_policy);
    const admin = pushCheckPolicy(p, .admin, &.{carol}, false, null);
    try testing.expect(admin.allow_purge and admin.host_repository == null);
    const relayer = pushCheckPolicy(p, .user, &.{bob}, true, host);
    try testing.expectEqual(push_check.AuthorPolicy.warn, relayer.author_policy);
}

test "X-Number does nothing: no action, so anyone may push it" {
    var fx: Fx = undefined;
    try fx.init("");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const c = try fx.commit(root, alice, "Number\n\nX-Number: 5\n");
    try fx.expectDenied("", try fx.push(alice, issue_ref, c));
    // The server's own number is the server's, even from an admin.
    const own = "Number\n\nProvider-ID: issuez:issues.example.org/p#5\n";
    _ = try fx.push(carol, issue_ref, try fx.commit(root, carol, own));
    try testing.expectEqualStrings("the host gives its numbers; ", fx.problems);
}

test "a role may be given an action on others' issues" {
    var fx: Fx = undefined;
    try fx.init("user allow comment field:Labels\n");
    defer fx.deinit();
    const root = try fx.aliceIssue();
    const c = try fx.commit(root, bob, "Label\n\nLabels: bug\n");
    try fx.expectDenied("", try fx.push(bob, issue_ref, c));
    // The rules replaced the defaults: no more own:field:State.
    const close = try fx.commit(root, alice, "Close issue\n\nState: closed\n");
    try fx.expectDenied("field:State", try fx.push(alice, issue_ref, close));
}
