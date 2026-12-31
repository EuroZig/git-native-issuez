//! Whether what a clone sent through the forge (`Sender`) came back in
//! the hub's copy of an issue: sync's `DeliveryCheck` for such a clone.
//! Then the hub's copy replaces the local one, so nothing is there twice.
//!
//! Each local-only commit counts as back when the hub's copy has it:
//!
//! - the root: the hub's root came from the forge issue it was sent as
//!   (the `Provider-ID` the record has);
//! - a comment: the hub has a comment with `X-Sent-Commit` naming it;
//! - a title, state or description change: the hub has a commit of yours
//!   that set the same value (a later change by someone else may have
//!   changed it again since);
//! - a comment's edit, delete or restore: the hub's copy of the comment
//!   had that text, or is deleted or not;
//! - reactions: the hub has your reactions as the local copy does.
//!
//! A local-only commit someone else wrote, or one changing what the forge
//! won't take from you (labels, assignees, dates), is never back: with
//! others that went, the issue is quarantined (`not_deliverable`), since
//! taking the hub's copy would lose it; alone, it is merged as usual.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ic = @import("../import/contract.zig");
const sync_mod = @import("../engine/sync.zig");
const issue_model = @import("../model/issue.zig");
const object = @import("../backend/object.zig");
const exporter = @import("Exporter.zig");
const sent_mod = @import("sent.zig");
const forgeEmoji = @import("Mirror.zig").forgeEmoji;

const Oid = object.Oid;
const Issue = issue_model.Issue;
const Comment = issue_model.Comment;

pub fn Checker(comptime B: type) type {
    return struct {
        const Self = @This();

        store: sent_mod.Store(B),
        repository: ?ic.Repository = null,
        /// A clone that pushes (`Sender.Mode.author`): its records only
        /// say what the push hands the hub, so only an issue the hub's
        /// mirror took in from the forge first, under its UUID, is judged.
        author: bool = false,
        /// The emails that are you here (git's identity, the hub's name
        /// for you); the forge's noreply address of the account that sent
        /// is you too.
        emails: []const []const u8,

        pub fn init(backend: *B, remote: []const u8, emails: []const []const u8) Self {
            return .{ .store = .{ .backend = backend, .remote = remote }, .emails = emails };
        }

        pub fn delivery(self: *Self) sync_mod.DeliveryCheck {
            return .{ .context = self, .check = check };
        }

        fn check(
            context: *anyopaque,
            arena: Allocator,
            local: Issue,
            remote: Issue,
            local_only: []const Oid,
        ) anyerror!sync_mod.Delivery {
            const self: *Self = @ptrCast(@alignCast(context));
            const loaded = try self.store.load(arena, local.id);
            const rec = loaded.record;
            const sent_as = rec.provider orelse return .not_sent;
            const r = exporter.repositoryOf(sent_as) orelse return .not_sent;
            if (self.repository) |expected| if (!expected.eql(r)) return .not_sent;
            const number = r.numberOf(sent_as) orelse return .not_sent;
            if (rec.number != number) return .not_sent;
            const came = remote.origin_provider_id;
            if (came == null or r.numberOf(came.?) != number) {
                if (self.author) return .not_sent;
                for (remote.provider_ids) |provider| {
                    if (r.numberOf(provider) == number) break;
                } else return .not_sent;
            }
            const me: Me = .{
                .emails = self.emails,
                .login = rec.account,
                .repository = r,
            };
            return judge(arena, me, rec, local, remote, local_only);
        }
    };
}

pub const Me = struct {
    emails: []const []const u8,
    login: ?[]const u8,
    repository: ?ic.Repository,

    pub fn is(me: Me, email: []const u8) bool {
        for (me.emails) |e| if (std.ascii.eqlIgnoreCase(email, e)) return true;
        const login = me.login orelse return false;
        const r = me.repository orelse return false;
        const l = exporter.noreplyLogin(r, email) orelse return false;
        return std.ascii.eqlIgnoreCase(l, login);
    }
};

/// The verdict on one issue, without the store: for tests and callers
/// that have the record already.
pub fn judge(
    arena: Allocator,
    me: Me,
    rec: sent_mod.Record,
    local: Issue,
    remote: Issue,
    local_only: []const Oid,
) Allocator.Error!sync_mod.Delivery {
    var only: std.AutoHashMapUnmanaged([Oid.max_byte_len]u8, void) = .empty;
    for (local_only) |o| try only.put(arena, o.bytes, {});
    var waiting = false;
    // Local-only commits the forge carries, and ones it doesn't.
    var sendable: usize = 0;
    var kept_here = false;

    if (only.contains(local.root.bytes)) {
        if (!me.is(local.author.email)) return .not_sent;
        const sent_as = rec.provider orelse return .waiting;
        const came = remote.origin_provider_id orelse return .not_sent;
        // Another forge issue under this UUID: not what was sent.
        if (!std.mem.eql(u8, came, sent_as)) return .not_sent;
        // The description it was sent with came with it.
        sendable += 1;
    }
    var reactions_checked = false;
    for (local.steps) |step| {
        if (!only.contains(step.oid.bytes)) continue;
        if (!me.is(step.author.email)) {
            kept_here = true;
            continue;
        }
        switch (step.what) {
            .comment => |idx| {
                const c = local.comments[idx];
                if (c.is_merge or isLink(c)) continue;
                const carried = for (c.changes) |ch| {
                    const title = std.mem.eql(u8, ch.key, "Title");
                    const state = std.mem.eql(u8, ch.key, "State") or
                        std.mem.eql(u8, ch.key, "Reason");
                    if (!title and !state) break false;
                } else true;
                if (!carried) {
                    kept_here = true;
                    continue;
                }
                sendable += 1;
                if (c.kind == .comment and !try backComment(arena, remote, c.oid)) waiting = true;
                for (c.changes) |ch| {
                    if (std.mem.eql(u8, ch.key, "Title")) {
                        if (!titleBack(me, remote, local.title)) waiting = true;
                    } else if (!stateBack(me, remote, local.state)) waiting = true;
                }
            },
            .event => |ev| {
                sendable += 1;
                switch (ev.kind) {
                    .description_edit => if (!descriptionBack(me, remote, local.description)) {
                        waiting = true;
                    },
                    .comment_edit, .comment_delete, .comment_restore => {
                        const target = ev.target orelse continue;
                        const mine = commentOf(local, target) orelse continue;
                        const theirs = try remoteComment(arena, remote, target) orelse {
                            waiting = true;
                            continue;
                        };
                        if (!commentBack(arena, mine, theirs)) waiting = true;
                    },
                    .reaction => if (!reactions_checked) {
                        reactions_checked = true;
                        if (!try reactionsBack(arena, me, local, remote)) waiting = true;
                    },
                    // No forge takes these: they stay here.
                    .thread_resolve, .thread_unresolve => {
                        sendable -= 1;
                        kept_here = true;
                    },
                }
            },
        }
    }
    // Nothing the forge carries: nothing went that way, merged as usual.
    if (sendable == 0) return .not_sent;
    if (kept_here) return .not_deliverable;
    return if (waiting) .waiting else .delivered;
}

/// A commit that only records where the issue or a comment is on a forge
/// (`Sender.link`): the hub's copy from that forge says as much.
fn isLink(c: Comment) bool {
    if (c.kind != .update) return false;
    if (c.provider_comment_id != null or c.exported_commit != null) return true;
    if (c.changes.len == 0) return false;
    for (c.changes) |ch| if (!std.mem.eql(u8, ch.key, "Provider-ID")) return false;
    return true;
}

fn trimmed(t: []const u8) []const u8 {
    return std.mem.trim(u8, t, " \t\r\n");
}

fn hexOf(arena: Allocator, oid: Oid) Allocator.Error![]const u8 {
    const h = oid.hex();
    return arena.dupe(u8, h.slice());
}

/// The hub's copy of a local comment: the same commit, or the import of
/// what was sent.
fn remoteComment(arena: Allocator, remote: Issue, oid: Oid) Allocator.Error!?Comment {
    const hex = try hexOf(arena, oid);
    for (remote.comments) |c| {
        if (c.oid.eql(oid)) return c;
        if (c.sent_commit) |s| if (std.mem.eql(u8, s, hex)) return c;
    }
    return null;
}

fn backComment(arena: Allocator, remote: Issue, oid: Oid) Allocator.Error!bool {
    return try remoteComment(arena, remote, oid) != null;
}

fn commentOf(issue: Issue, oid: Oid) ?Comment {
    for (issue.comments) |c| if (c.oid.eql(oid)) return c;
    return null;
}

/// The hub's copy had the local text once, and is deleted or not as the
/// local one is.
fn commentBack(arena: Allocator, mine: Comment, theirs: Comment) bool {
    if (mine.deleted != theirs.deleted) return false;
    if (mine.deleted) return true;
    const want = trimmed(textOf(arena, mine) catch return false);
    if (std.mem.eql(u8, trimmed(textOf(arena, theirs) catch return false), want)) return true;
    for (theirs.history) |rev| if (std.mem.eql(u8, trimmed(rev.text), want)) return true;
    return false;
}

fn textOf(arena: Allocator, c: Comment) Allocator.Error![]const u8 {
    if (c.history.len > 0) return c.history[c.history.len - 1].text;
    if (c.body.len == 0) return c.head;
    const body = try std.mem.join(arena, "\n", c.body);
    return std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ c.head, body });
}

/// A commit of yours in the hub's copy set this title (or opened it so).
fn titleBack(me: Me, remote: Issue, title: []const u8) bool {
    if (me.is(remote.author.email) and std.mem.eql(u8, remote.root_subject, title)) return true;
    for (remote.comments) |c| {
        if (!me.is(c.author.email)) continue;
        for (c.changes) |ch| if (std.mem.eql(u8, ch.key, "Title")) {
            if (ch.new) |v| if (std.mem.eql(u8, v, title)) return true;
        };
    }
    return std.mem.eql(u8, remote.title, title) and me.is(remote.author.email);
}

fn stateBack(me: Me, remote: Issue, state: anytype) bool {
    const want = state.text();
    for (remote.comments) |c| {
        if (!me.is(c.author.email)) continue;
        const s = c.state_change orelse continue;
        if (std.mem.eql(u8, s.text(), want)) return true;
    }
    // Opened by you, never closed: open came with it.
    return std.mem.eql(u8, want, "open") and me.is(remote.author.email) and
        std.mem.eql(u8, remote.state.text(), "open");
}

fn descriptionBack(me: Me, remote: Issue, description: []const u8) bool {
    const want = trimmed(description);
    for (remote.description_history) |rev| {
        if (!me.is(rev.author.email)) continue;
        if (std.mem.eql(u8, trimmed(rev.text), want)) return true;
    }
    return false;
}

/// Your reactions on the hub's copy are the local copy's.
fn reactionsBack(arena: Allocator, me: Me, local: Issue, remote: Issue) Allocator.Error!bool {
    for (local.reactions) |x| {
        if (!anyMe(me, x.users) or forgeEmoji(x.emoji) == null) continue;
        if (!try hasMine(arena, me, remote, x.target, x.emoji)) return false;
    }
    for (remote.reactions) |x| {
        if (!anyMe(me, x.users)) continue;
        // The local target of the hub's: the same commit, or what it was sent as.
        const t = if (x.target) |rt| localTarget(local, remote, rt) orelse continue else null;
        if (!hasMineLocal(me, local, t, x.emoji)) return false;
    }
    return true;
}

fn anyMe(me: Me, users: []const issue_model.ReactionUser) bool {
    for (users) |u| if (me.is(u.email)) return true;
    return false;
}

fn hasMine(arena: Allocator, me: Me, remote: Issue, target: ?Oid, emoji: []const u8) !bool {
    const want: ?Oid = if (target) |t| blk: {
        const rc = try remoteComment(arena, remote, t) orelse return false;
        break :blk rc.oid;
    } else null;
    for (remote.reactions) |x| {
        if (!sameTarget(x.target, want) or !sameEmoji(x.emoji, emoji)) continue;
        if (anyMe(me, x.users)) return true;
    }
    return false;
}

fn hasMineLocal(me: Me, local: Issue, target: ?Oid, emoji: []const u8) bool {
    for (local.reactions) |x| {
        if (!sameTarget(x.target, target) or !sameEmoji(x.emoji, emoji)) continue;
        if (anyMe(me, x.users)) return true;
    }
    return false;
}

fn localTarget(local: Issue, remote: Issue, remote_oid: Oid) ?Oid {
    for (remote.comments) |c| {
        if (!c.oid.eql(remote_oid)) continue;
        if (commentOf(local, c.oid)) |lc| return lc.oid;
        const s = c.sent_commit orelse return null;
        for (local.comments) |lc| {
            const h = lc.oid.hex();
            if (std.mem.eql(u8, h.slice(), s)) return lc.oid;
        }
    }
    return null;
}

fn sameEmoji(a: []const u8, b: []const u8) bool {
    const x = forgeEmoji(a) orelse return std.mem.eql(u8, a, b);
    const y = forgeEmoji(b) orelse return false;
    return std.mem.eql(u8, x, y);
}

const sameTarget = @import("Mirror.zig").sameTarget;

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const FakeForge = @import("../import/FakeForge.zig");
const repo_mod = @import("../engine/repo.zig");
const mirror_mod = @import("Mirror.zig");
const Sender = @import("Sender.zig").Sender;
const sender_mod = @import("Sender.zig");
const text = @import("text.zig");

const Mirror = mirror_mod.Mirror(GitSim, FakeForge);

/// A hub with a GitHub mirror, and ada's clone of it that can't push.
const Two = struct {
    arena: Allocator,
    world: GitSim.World,
    gh: FakeForge,
    bot: ic.User = undefined,
    ada: ic.User = .{ .login = "ada", .id = 7, .name = "Ada" },
    sim: *GitSim = undefined,

    const hub_identity: GitSim.World.Identity = .{};
    const ada_identity: GitSim.World.Identity = .{ .name = "Ada", .email = "ada@example.org" };
    const ada_config: []const GitSim.World.ConfigEntry = &.{.{
        .key = "remote.origin.url",
        .value = "sim:hub",
    }};

    fn init(t: *Two, arena: Allocator, seed: u64) void {
        t.* = .{
            .arena = arena,
            .world = .{ .seed = seed, .clones = &.{
                .{ .name = "hub" },
                .{ .name = "ada", .config = ada_config },
            } },
            .gh = .init(arena),
        };
        t.gh.repo = .{ .forge = .github, .host = "github.com", .owner = "acme", .name = "app" };
        t.gh.clock = 1_800_000_000;
        t.bot = t.gh.account;
    }

    /// Opens a clone: 0 the hub, 1 ada's. `done` writes it back.
    fn open(t: *Two, idx: usize) !repo_mod.Repo(GitSim) {
        t.world.identity = if (idx == 0) hub_identity else ada_identity;
        t.sim = try t.arena.create(GitSim);
        t.sim.* = try GitSim.init(t.arena, &t.world, idx);
        return .init(t.sim);
    }

    fn done(t: *Two) !void {
        try t.sim.commit();
    }

    fn mirror(t: *Two) !mirror_mod.Result {
        const repo = try t.open(0);
        const targets = [_]Mirror.Target{.{ .name = "github", .forge = &t.gh, .is_default = true }};
        var m = Mirror.init(repo, &targets);
        const r = try m.run(t.arena, .{});
        try t.done();
        return r;
    }

    fn send(t: *Two) !@import("Sender.zig").Result {
        return t.sendAs(.outsider);
    }

    fn sendAs(t: *Two, mode: @import("Sender.zig").Mode) !@import("Sender.zig").Result {
        const repo = try t.open(1);
        t.gh.account = t.ada;
        defer t.gh.account = t.bot;
        var s = Sender(GitSim, FakeForge).init(repo, &t.gh);
        const r = try s.run(t.arena, .{ .remote = "origin", .mode = mode });
        try t.done();
        return r;
    }

    /// ada's sync with push access, sending as her: merge, send as
    /// her, record the links, push, drop the records the hub has.
    fn syncAsAuthor(t: *Two) !@import("Sender.zig").Result {
        _ = try t.merge();
        const r = try t.sendAs(.author);
        const sender = @import("Sender.zig");
        var repo = try t.open(1);
        _ = try sender.link(GitSim, repo, t.arena, "origin", t.gh.repo);
        try t.done();
        _ = try t.open(1);
        const s = sync_mod.Sync(GitSim).init(t.sim);
        _ = try s.push(t.arena, "origin", .{});
        try t.done();
        repo = try t.open(1);
        try sender.forget(GitSim, repo, t.arena, "origin");
        try t.done();
        return r;
    }

    fn merge(t: *Two) !sync_mod.MergeReport {
        _ = try t.open(1);
        var checker = Checker(GitSim).init(t.sim, "origin", &.{ada_identity.email});
        const s = sync_mod.Sync(GitSim).init(t.sim);
        const r = try s.merge(t.arena, "origin", .{ .delivery = checker.delivery() });
        try t.done();
        return r;
    }

    fn entry(r: sync_mod.MergeReport, id: []const u8) ?sync_mod.Entry {
        for (r.entries) |e| if (std.mem.eql(u8, e.id, id)) return e;
        return null;
    }
};

test "delivery: what a clone sent through the forge comes back and takes the hub's copy" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: Two = undefined;
    t.init(arena, 31);

    // The hub's issue, on GitHub.
    var hub = try t.open(0);
    const h = try hub.create(arena, .{ .title = "Hub's", .body = "From the hub." }, .{});
    try t.done();
    _ = try t.mirror();

    // ada fetches it, opens one of her own, comments on both, reacts.
    _ = try t.merge();
    var ada = try t.open(1);
    const n = try ada.create(arena, .{ .title = "From Ada", .body = "Details." }, .{});
    const more = try ada.comment(arena, n.id, .{ .text = "More" }, .{});
    const too = try ada.comment(arena, h.id, .{ .text = "Me too" }, .{});
    _ = try ada.react(arena, h.id, .{ .emoji = "+1" }, .{});
    try t.done();
    const sent = try t.send();
    try testing.expectEqual(@as(usize, 0), sent.failures.len);
    try testing.expectEqual(@as(usize, 1), sent.count(.issue));
    try testing.expectEqual(@as(usize, 2), sent.count(.comment));
    try testing.expectEqual(@as(usize, 1), sent.count(.react));

    // Before the mirror runs: nothing back, nothing merged away.
    const early = try t.merge();
    try testing.expect(Two.entry(early, n.id) == null);
    try testing.expectEqual(sync_mod.Outcome.local_ahead, Two.entry(early, h.id).?.outcome);
    // The hub moved meanwhile: ada's copy waits, unmerged.
    hub = try t.open(0);
    _ = try hub.comment(arena, h.id, .{ .text = "From the hub, meanwhile" }, .{});
    try t.done();
    const moved = try t.merge();
    try testing.expectEqual(sync_mod.Outcome.waiting, Two.entry(moved, h.id).?.outcome);

    const m = try t.mirror();
    try testing.expectEqual(@as(usize, 0), m.failures.len);
    try testing.expect(m.pulled[0].sent >= 2);

    const back = try t.merge();
    const en = Two.entry(back, n.id).?;
    const eh = Two.entry(back, h.id).?;
    try testing.expect(en.outcome == .replaced);
    try testing.expect(eh.outcome == .replaced);

    // ada's copies are the hub's now; hers are kept aside.
    hub = try t.open(0);
    const hub_n = (try hub.find(arena, n.id)).?;
    const hub_h = (try hub.find(arena, h.id)).?;
    ada = try t.open(1);
    const ada_n = (try ada.find(arena, n.id)).?;
    const ada_h = (try ada.find(arena, h.id)).?;
    try testing.expect(ada_n.tip.eql(hub_n.tip));
    try testing.expect(ada_h.tip.eql(hub_h.tip));
    try testing.expectEqualStrings("Details.", ada_n.description);
    var me_too: usize = 0;
    for (ada_h.comments) |c| {
        if (c.kind == .comment and std.mem.eql(u8, c.subject, "Me too")) me_too += 1;
    }
    try testing.expectEqual(@as(usize, 1), me_too);
    const kept = try sync_mod.replacedRef(arena, "origin", .issues, n.id, en.outcome.replaced);
    try testing.expect(try t.sim.resolveRef(kept) != null);
    _ = more;
    _ = too;

    // Nothing to send again, nothing to merge.
    const again = try t.send();
    try testing.expectEqual(@as(u32, 0), again.writes);
    const after = try t.merge();
    try testing.expectEqual(sync_mod.Outcome.up_to_date, Two.entry(after, n.id).?.outcome);

    // Edits come back the same way.
    ada = try t.open(1);
    _ = try ada.edit(arena, n.id, .{ .title = "From Ada, sharper" }, .{});
    _ = try ada.setState(arena, n.id, .{ .state = .closed }, .{});
    try t.done();
    const edits = try t.send();
    try testing.expectEqual(@as(usize, 1), edits.count(.title));
    try testing.expectEqual(@as(usize, 1), edits.count(.state));
    _ = try t.mirror();
    const edited = try t.merge();
    try testing.expect(Two.entry(edited, n.id).?.outcome == .replaced);
    ada = try t.open(1);
    const ada_n2 = (try ada.find(arena, n.id)).?;
    try testing.expectEqualStrings("From Ada, sharper", ada_n2.title);
    try testing.expectEqualStrings("closed", ada_n2.state.text());

    // A label stays here: what went with it can't replace the issue.
    _ = try ada.edit(arena, n.id, .{ .add_labels = &.{"mine"} }, .{});
    _ = try ada.comment(arena, n.id, .{ .text = "And a label" }, .{});
    try t.done();
    _ = try t.send();
    _ = try t.mirror();
    const kept_here = try t.merge();
    const ek = Two.entry(kept_here, n.id).?;
    try testing.expectEqual(sync_mod.Reason.not_deliverable, ek.outcome.quarantined);
}

test "delivery: a waiting issue stays out of the push and holds back no other" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: Two = undefined;
    t.init(arena, 33);

    var hub = try t.open(0);
    const h = try hub.create(arena, .{ .title = "Hub's", .body = "From the hub." }, .{});
    try t.done();
    _ = try t.mirror();
    _ = try t.merge();
    var ada = try t.open(1);
    _ = try ada.comment(arena, h.id, .{ .text = "Me too" }, .{});
    try t.done();
    _ = try t.send();
    hub = try t.open(0);
    _ = try hub.comment(arena, h.id, .{ .text = "From the hub, meanwhile" }, .{});
    try t.done();

    // A check that fails waits: an ordinary merge would keep "Me too" twice.
    _ = try t.open(1);
    const failing: sync_mod.DeliveryCheck = .{ .context = undefined, .check = struct {
        fn f(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: issue_model.Issue,
            _: issue_model.Issue,
            _: []const object.Oid,
        ) anyerror!sync_mod.Delivery {
            return error.Unreadable;
        }
    }.f };
    const failed = try sync_mod.Sync(GitSim).init(t.sim).merge(arena, "origin", .{
        .delivery = failing,
    });
    try t.done();
    try testing.expectEqual(sync_mod.Outcome.waiting, Two.entry(failed, h.id).?.outcome);

    // Not sent, and nothing to wait for: the push takes it.
    ada = try t.open(1);
    const other = try ada.create(arena, .{ .title = "Not sent" }, .{});
    try t.done();
    _ = try t.open(1);
    var checker = Checker(GitSim).init(t.sim, "origin", &.{Two.ada_identity.email});
    const s = sync_mod.Sync(GitSim).init(t.sim);
    const pushed = try s.push(arena, "origin", .{ .delivery = checker.delivery() });
    try t.done();
    try testing.expectEqual(@as(usize, 1), pushed.pushed);
    var waited = false;
    for (pushed.merges) |m| if (Two.entry(m, h.id)) |e| {
        if (e.outcome == .waiting) waited = true;
    };
    try testing.expect(waited);
    hub = try t.open(0);
    try testing.expect(try hub.find(arena, other.id) != null);
    const hub_h = (try hub.find(arena, h.id)).?;
    for (hub_h.comments) |c| try testing.expect(!std.mem.eql(u8, c.subject, "Me too"));
}

test "delivery: a local change alone, nothing sent, merges as usual" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: Two = undefined;
    t.init(arena, 32);
    var hub = try t.open(0);
    const h = try hub.create(arena, .{ .title = "Hub's" }, .{});
    try t.done();
    _ = try t.mirror();
    _ = try t.merge();
    var ada = try t.open(1);
    _ = try ada.comment(arena, h.id, .{ .text = "Sent once" }, .{});
    try t.done();
    _ = try t.send();
    _ = try t.mirror();
    try testing.expect(Two.entry(try t.merge(), h.id).?.outcome == .replaced);
    // A label here, the hub's comment there: merged, as without sending.
    ada = try t.open(1);
    _ = try ada.edit(arena, h.id, .{ .add_labels = &.{"local"} }, .{});
    try t.done();
    hub = try t.open(0);
    _ = try hub.comment(arena, h.id, .{ .text = "Hub" }, .{});
    try t.done();
    const r = try t.merge();
    try testing.expect(Two.entry(r, h.id).?.outcome == .merged);
}

test "send as me with push access: the forge has your posts, the mirror links them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t: Two = undefined;
    t.init(arena, 33);

    var hub = try t.open(0);
    const h = try hub.create(arena, .{ .title = "Hub's", .body = "From the hub." }, .{});
    try t.done();
    _ = try t.mirror();
    try testing.expectEqual(@as(usize, 1), t.gh.count());

    // ada can push. Her own issue, comments on both.
    _ = try t.merge();
    var ada = try t.open(1);
    const n = try ada.create(arena, .{ .title = "From Ada", .body = "Details." }, .{});
    _ = try ada.comment(arena, n.id, .{ .text = "More" }, .{});
    const too = try ada.comment(arena, h.id, .{ .text = "Me too" }, .{});
    _ = try ada.react(arena, h.id, .{ .emoji = "+1" }, .{});
    try t.done();
    const sent = try t.syncAsAuthor();
    try testing.expectEqual(@as(usize, 0), sent.failures.len);
    try testing.expectEqual(@as(usize, 1), sent.count(.issue));
    try testing.expectEqual(@as(usize, 2), sent.count(.comment));
    // Reactions go with the mirror.
    try testing.expectEqual(@as(usize, 0), sent.count(.react));

    // The hub has her commits and the links; nothing waits.
    hub = try t.open(0);
    const hub_n = (try hub.find(arena, n.id)).?;
    try testing.expect(hub_n.provider_ids.len == 1);
    ada = try t.open(1);
    const left = try sender_mod.waiting(GitSim, ada, arena, "origin");
    try testing.expectEqual(@as(usize, 0), left.len);

    // The mirror posts nothing of hers again and imports nothing back.
    const m = try t.mirror();
    try testing.expectEqual(@as(usize, 0), m.failures.len);
    try testing.expectEqual(@as(u32, 0), m.pulled[0].imported);
    try testing.expectEqual(@as(usize, 2), t.gh.count());
    const gn = t.gh.get(2).?;
    try testing.expectEqualStrings("ada", gn.author);
    try testing.expectEqualStrings("Details.", text.withoutMarker(gn.body));
    try testing.expectEqual(@as(usize, 1), gn.comments.items.len);
    try testing.expectEqualStrings("ada", gn.comments.items[0].author);
    const gh_h = t.gh.get(1).?;
    try testing.expectEqual(@as(usize, 1), gh_h.comments.items.len);
    try testing.expectEqualStrings("ada", gh_h.comments.items[0].author);
    hub = try t.open(0);
    const hub_h = (try hub.find(arena, h.id)).?;
    var texts: usize = 0;
    for (hub_h.comments) |c| texts += @intFromBool(c.kind == .comment);
    try testing.expectEqual(@as(usize, 1), texts);

    // Her edits go as her; the mirror leaves her posts as they are.
    _ = try t.merge();
    ada = try t.open(1);
    _ = try ada.edit(arena, n.id, .{
        .title = "From Ada, sharper",
        .description = "More details.",
    }, .{});
    _ = try ada.commentEvent(arena, h.id, .{
        .target = too.tip,
        .event = .edit,
        .text = "Me too, on 2.1",
    }, .{});
    try t.done();
    const edits = try t.syncAsAuthor();
    try testing.expectEqual(@as(usize, 1), edits.count(.title));
    try testing.expectEqual(@as(usize, 1), edits.count(.description));
    try testing.expectEqual(@as(usize, 1), edits.count(.comment_edit));
    const m2 = try t.mirror();
    try testing.expectEqual(@as(usize, 0), m2.failures.len);
    const gn2 = t.gh.get(2).?;
    try testing.expectEqualStrings("From Ada, sharper", gn2.title);
    try testing.expectEqualStrings("More details.", gn2.body);
    try testing.expectEqualStrings("Me too, on 2.1", t.gh.get(1).?.comments.items[0].body);
    hub = try t.open(0);
    const hub_n2 = (try hub.find(arena, n.id)).?;
    try testing.expectEqualStrings("From Ada, sharper", hub_n2.title);
    try testing.expectEqualStrings("More details.", hub_n2.description);

    // Hers that the mirror posted before she sent as herself: its to edit.
    _ = try t.merge();
    ada = try t.open(1);
    const old = try ada.create(arena, .{ .title = "Pushed only" }, .{});
    try t.done();
    _ = try t.open(1);
    _ = try sync_mod.Sync(GitSim).init(t.sim).push(arena, "origin", .{});
    try t.done();
    _ = try t.mirror();
    const posted = t.gh.count();
    _ = try t.merge();
    ada = try t.open(1);
    _ = try ada.edit(arena, old.id, .{ .title = "Pushed only, renamed" }, .{});
    try t.done();
    const none = try t.syncAsAuthor();
    try testing.expectEqual(@as(usize, 0), none.sent.len);
    _ = try t.mirror();
    try testing.expectEqual(posted, t.gh.count());
    try testing.expectEqualStrings("Pushed only, renamed", t.gh.get(posted).?.title);
}
