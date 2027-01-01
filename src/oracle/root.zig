//! The oracle: a separate, simple statement of what a command may do to a
//! world. It must not import the engine, only object primitives and the
//! world format. When the two disagree, one of them has a bug.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const object = issuez.backend.object;
const hex_fmt = issuez.format.hex;
const trailers = issuez.format.trailers;
const attachment_fmt = issuez.format.attachment;
const World = issuez.backend.GitSim.World;
const Oid = object.Oid;

pub const command = @import("command.zig");
pub const Command = command.Command;
pub const purge = @import("purge.zig");
pub const patch = @import("patch.zig");
pub const push_check = @import("push_check.zig");

/// Reasons a transition was rejected, and checks left out.
pub const Report = struct {
    arena: Allocator,
    violations: std.ArrayList([]const u8) = .empty,
    /// Parts of the transition the oracle has no rule for, so a gap in its
    /// coverage shows up in the fuzzer's statistics.
    skipped: std.ArrayList([]const u8) = .empty,

    pub fn fail(r: *Report, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try r.violations.append(r.arena, try std.fmt.allocPrint(r.arena, fmt, args));
    }

    pub fn skip(r: *Report, reason: []const u8) Allocator.Error!void {
        try r.skipped.append(r.arena, reason);
    }

    pub fn ok(r: Report) bool {
        return r.violations.items.len == 0;
    }
};

/// What git-native-issuez may write. Nothing else may change.
pub const owned_prefixes = [_][]const u8{
    "refs/issues/",
    "refs/milestones/",
    "refs/attachments/",
    "refs/issuez-sync/",
    "refs/issuez-guard/",
    "refs/issuez-cache/",
    "refs/issuez-purged/",
    pin_prefix,
    draft_prefix,
};

/// A patch's revisions, `refs/patches/<uuid>/<oid>` (format.md §12).
pub const pin_prefix = "refs/patches/";
pub const draft_prefix = "refs/issuez-drafts/";

pub fn isOwnedRef(name: []const u8) bool {
    for (owned_prefixes) |p| if (std.mem.startsWith(u8, name, p)) return true;
    // Fetch staging: refs/remotes/<remote>/{issues,milestones,attachments,issuez-patches}/
    if (std.mem.startsWith(u8, name, "refs/remotes/")) {
        const rest = name["refs/remotes/".len..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse return false;
        const ns = rest[slash + 1 ..];
        for ([_][]const u8{ "issues/", "milestones/", "attachments/", "issuez-patches/" }) |p|
            if (std.mem.startsWith(u8, ns, p)) return true;
    }
    return false;
}

/// Local refs that serialize guarded writes, see the engine's
/// `guard_ref_prefix`. The per-command rules ignore them.
const guard_prefix = "refs/issuez-guard/";

/// Local caches, see the engine's `parent_cache_ref`. The per-command
/// rules ignore them; `checkParentCache` checks what they say.
const cache_prefix = "refs/issuez-cache/";

/// Must hold whatever the command.
pub fn checkInvariants(
    arena: Allocator,
    before: World,
    after: World,
    report: *Report,
) Allocator.Error!void {
    return invariants(arena, before, after, true, report);
}

fn invariants(
    arena: Allocator,
    before: World,
    after: World,
    /// No branch may move.
    foreign: bool,
    report: *Report,
) Allocator.Error!void {
    if (before.format != after.format) try report.fail("object format changed", .{});
    if (!std.mem.eql(u8, before.identity.name, after.identity.name) or
        !std.mem.eql(u8, before.identity.email, after.identity.email))
        try report.fail("world identity changed", .{});
    if (after.clock.now < before.clock.now) try report.fail("clock went backwards", .{});
    if (before.clones.len != after.clones.len) {
        try report.fail(
            "number of clones changed ({d} -> {d})",
            .{ before.clones.len, after.clones.len },
        );
        return;
    }
    for (before.clones, after.clones) |b, a| {
        if (!std.mem.eql(u8, b.name, a.name)) {
            try report.fail("clone renamed or reordered ('{s}' -> '{s}')", .{ b.name, a.name });
            continue;
        }
        try checkClone(arena, before.format, b, a, report);
        if (foreign) try checkForeign(b, a, report);
    }
}

/// Refs outside our namespaces never change.
fn checkForeign(b: World.Clone, a: World.Clone, report: *Report) Allocator.Error!void {
    for (b.refs) |r| if (!isOwnedRef(r.name)) {
        const now = findRef(a, r.name);
        if (now == null or !std.mem.eql(u8, now.?, r.oid))
            try report.fail("clone '{s}': foreign ref {s} was changed", .{ a.name, r.name });
    };
    for (a.refs) |r| if (!isOwnedRef(r.name) and findRef(b, r.name) == null)
        try report.fail("clone '{s}': foreign ref {s} was created", .{ a.name, r.name });
}

fn checkClone(
    arena: Allocator,
    format: object.ObjectFormat,
    b: World.Clone,
    a: World.Clone,
    report: *Report,
) Allocator.Error!void {
    const before_objects = try objectSet(arena, format, b);
    const after_objects = try objectSet(arena, format, a);

    // Objects never disappear.
    var it = before_objects.keyIterator();
    while (it.next()) |hex| if (!after_objects.contains(hex.*))
        try report.fail("clone '{s}': object {s} disappeared", .{ a.name, hex.* });

    // Refs point at existing objects, issue refs only reach empty-tree
    // commits.
    for (a.refs) |r| {
        const o = after_objects.get(r.oid) orelse {
            try report.fail(
                "clone '{s}': ref {s} points at missing object {s}",
                .{ a.name, r.name, r.oid },
            );
            continue;
        };
        if (std.mem.startsWith(u8, r.name, "refs/issues/") or std.mem.startsWith(
            u8,
            r.name,
            "refs/milestones/",
        )) {
            try checkEmptyTreeHistory(arena, format, a.name, r.name, o, after_objects, report);
        }
    }

    // Guard refs stay, except a purged issue's, and only move to a tip
    // this step wrote to an issue or milestone.
    for (b.refs) |r| if (std.mem.startsWith(u8, r.name, guard_prefix)) {
        const kept = for (a.refs) |n| {
            if (std.mem.eql(u8, n.name, r.name)) break true;
        } else false;
        if (!kept and !try guardOfPurged(arena, format, b, a, r.name))
            try report.fail("clone '{s}': guard ref {s} deleted", .{ a.name, r.name });
    };
    for (a.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, guard_prefix)) continue;
        const old = for (b.refs) |o| {
            if (std.mem.eql(u8, o.name, r.name)) break o.oid;
        } else null;
        if (old != null and std.mem.eql(u8, old.?, r.oid)) continue;
        // Or under such a tip: sync applies a purge, then merges on top.
        const ca = try commands.Clone.init(arena, format, a);
        const written = for (a.refs) |t| {
            if (!std.mem.startsWith(u8, t.name, "refs/issues/") and
                !std.mem.startsWith(u8, t.name, "refs/milestones/")) continue;
            const was = for (b.refs) |o| {
                if (std.mem.eql(u8, o.name, t.name)) break o.oid;
            } else null;
            if (was != null and std.mem.eql(u8, was.?, t.oid)) continue;
            if (std.mem.eql(u8, t.oid, r.oid)) break true;
            if (std.mem.startsWith(u8, t.name, "refs/issues/") and
                try isAncestorIn(ca, r.oid, t.oid)) break true;
        } else false;
        if (!written) try report.fail(
            "clone '{s}': guard ref {s} moved to a commit no write made",
            .{ a.name, r.name },
        );
    }

    // LFS objects are never deleted, in either store.
    for (b.lfs) |o| {
        const kept = for (a.lfs) |n| {
            if (n.store == o.store and std.mem.eql(u8, n.sha256, o.sha256)) break true;
        } else false;
        if (!kept) try report.fail(
            "clone '{s}': LFS object {s} disappeared",
            .{ a.name, o.sha256 },
        );
    }

    try checkParentCache(arena, format, a, report);
}

/// A guard of an issue this step purged: `<uuid>` with an issue tombstone
/// now, or `number-<n>` of an issue that went.
fn guardOfPurged(
    arena: Allocator,
    format: object.ObjectFormat,
    b: World.Clone,
    a: World.Clone,
    name: []const u8,
) Allocator.Error!bool {
    const rest = name[guard_prefix.len..];
    const ca = try commands.Clone.init(arena, format, a);
    if (!std.mem.startsWith(u8, rest, "number-")) {
        const t = (try purge.of(ca, rest)) orelse return false;
        return t.issue;
    }
    const cb = try commands.Clone.init(arena, format, b);
    for (b.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, "refs/issues/") or findRef(a, r.name) != null) continue;
        const t = (try purge.of(ca, r.name["refs/issues/".len..])) orelse continue;
        if (!t.issue) continue;
        const n = cb.naive(r.oid) catch continue;
        if (std.mem.eql(u8, n.number, rest["number-".len..])) return true;
    }
    return false;
}

/// No issue here still has text its tombstone purged, and no purged
/// issue is here (format.md §10). `only`: just that issue's tombstone.
fn checkPurgedStay(
    arena: Allocator,
    c: commands.Clone,
    what: []const u8,
    only: ?[]const u8,
    report: *Report,
) Allocator.Error!void {
    _ = arena;
    for (c.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, purge.prefix)) continue;
        const id = r.name[purge.prefix.len..];
        if (only) |o| if (!std.mem.eql(u8, o, id)) continue;
        const t = try purge.read(c, r.oid);
        const issue = try std.fmt.allocPrint(c.arena, "refs/issues/{s}", .{id});
        if (t.issue) for (c.clone.refs) |x| if (pinOfPatch(x.name, id))
            try report.fail("{s} has {s} of a purged patch", .{ what, x.name });
        const tip = c.ref(issue) orelse continue;
        if (t.issue) {
            try report.fail("{s} has purged issue {s}", .{ what, id });
        } else if (try purge.leaks(c, tip, t)) |hex| {
            try report.fail("{s}: {s} still has purged commit {s}", .{ what, id, hex[0..7] });
        }
    }
}

/// Patch `id`'s own pins, and its drafts.
fn pinOfPatch(name: []const u8, id: []const u8) bool {
    if (std.mem.startsWith(u8, name, draft_prefix))
        return std.mem.eql(u8, name[draft_prefix.len..], id);
    return std.mem.startsWith(u8, name, pin_prefix) and
        std.mem.startsWith(u8, name[pin_prefix.len..], id);
}

/// `refs/remotes/.../issues/<id>`, `.../attachments/<id>`, or sync's
/// records of it, but not `seen/`. For the `whole` issue a patch's
/// revisions too, wherever they are pinned.
fn namesPurged(name: []const u8, id: []const u8, whole: bool) bool {
    if (whole and pinOfPatch(name, id)) return true;
    if (!std.mem.startsWith(u8, name, "refs/remotes/") and
        !std.mem.startsWith(u8, name, "refs/issuez-sync/")) return false;
    if (std.mem.startsWith(u8, name, "refs/issuez-sync/")) {
        var parts = std.mem.splitScalar(u8, name["refs/issuez-sync/".len..], '/');
        _ = parts.next();
        if (std.mem.eql(u8, parts.next() orelse "", "seen")) return false;
    }
    var parts = std.mem.splitScalar(u8, name, '/');
    var prev: []const u8 = "";
    while (parts.next()) |p| {
        if (std.mem.eql(u8, p, id) and
            (std.mem.eql(u8, prev, "issues") or std.mem.eql(u8, prev, "attachments") or
                (whole and std.mem.eql(u8, prev, "patches")))) return true;
        prev = p;
    }
    return false;
}

/// A purge: a tombstone commit on the old tombstone, and the issue gone
/// or rewritten by the oracle's own statement of the rule (format.md §10).
fn checkPurge(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.Purge,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    if (!configEqual(b.clone, a.clone)) try report.fail("purge changed config", .{});
    const name = (try targetRef(b, x.id, report, "purge")) orelse return;
    const id = name["refs/issues/".len..];
    const tip = b.ref(name).?;
    const tomb_name = try std.fmt.allocPrint(arena, "{s}{s}", .{ purge.prefix, id });
    const derived = try std.fmt.allocPrint(arena, "refs/attachments/{s}", .{id});
    const old_tomb = b.ref(tomb_name);
    // A purged issue that came back another way is purged again, whatever
    // the purge names.
    const came_back = if (old_tomb) |ot| (try purge.read(b, ot)).issue else false;
    var first: ?[]const u8 = null;
    if (!came_back) if (x.comment) |cp| {
        var found: ?[]const u8 = null;
        for (try commentCommits(arena, b, tip)) |hex| {
            if (!std.mem.startsWith(u8, hex, cp)) continue;
            // The root holds the title: purging it is purging the issue.
            if (b.commit(hex).?.parents.len == 0) continue;
            if (found != null) return report.fail("purge succeeded with an ambiguous comment", .{});
            found = hex;
        }
        const hex = found orelse return report.fail(
            "purge succeeded on a comment that isn't there",
            .{},
        );
        const history = try b.reach(tip);
        const recorded: purge.Tomb = if (old_tomb) |ot| try purge.read(b, ot) else .{};
        first = try purge.targetId(b, &history, hex, recorded);
        if (recorded.covers(first.?)) {
            // Purged and recorded already: nothing to write.
            const block = try commands.trailersOf(arena, b.commit(hex).?.message);
            if (std.mem.eql(u8, trailers.lastValue(block, "X-Purged") orelse "", "true")) {
                if ((try refChanges(arena, b, a)).len != 0)
                    try report.fail("purge of a purged comment changed refs", .{});
                return;
            }
        }
    };
    const new_tomb = a.ref(tomb_name) orelse return report.fail("purge wrote no tombstone", .{});
    const tc = a.commit(new_tomb) orelse return report.fail("tombstone is not a commit", .{});
    const want_parents: usize = if (old_tomb != null) 1 else 0;
    if (tc.parents.len != want_parents or (old_tomb != null and
        !std.mem.eql(u8, tc.parents[0].hex().slice(), old_tomb.?)))
        try report.fail("purge: the tombstone commit isn't on the old tombstone", .{});
    if (!tc.tree.eql(object.emptyTree(world.format))) try report.fail("purge: non-empty tree", .{});
    try checkIdentity(world, tc, report);
    var want: std.ArrayList(commands.Trailer) = .empty;
    try want.append(
        arena,
        .{ .key = "X-Purge", .value = if (first == null) "issue" else "comment" },
    );
    if (first) |f| try want.append(arena, .{ .key = "X-Purged-Commit", .value = f });
    // A whole issue is named by its root, whatever its UUID.
    if (first == null) {
        var walk = try b.walk(tip);
        const root = while (try walk.next()) |w| {
            if (w.commit.parents.len == 0) break w.hex;
        } else return error.NoRule;
        try want.append(arena, .{ .key = "X-Purged-Root", .value = root });
    }
    if (x.reason) |r| if (r.len > 0) try want.append(arena, .{ .key = "Reason", .value = r });
    try expectBlock(report, "purge", try commands.trailersOf(arena, tc.message), want.items);

    var new_tip: ?[]const u8 = null;
    if (first) |f| {
        var set: std.ArrayList([]const u8) = .empty;
        if (old_tomb) |ot| try set.appendSlice(arena, (try purge.read(b, ot)).comments);
        if (!commands.containsText(set.items, f)) try set.append(arena, f);
        new_tip = (try purge.rewrite(b, tip, set.items)) orelse return error.NoRule;
        const got = a.ref(name) orelse return report.fail("comment purge deleted {s}", .{name});
        if (!std.mem.eql(u8, got, new_tip.?)) try report.fail(
            "purge: {s} is {s}, the rewrite gives {s}",
            .{ id, got[0..7], new_tip.?[0..7] },
        );
    } else if (a.ref(name) != null) try report.fail("purge left {s}", .{name});

    // Only the issue, its tombstone, its derived ref, and deletes of the
    // refs that still reach the old history.
    for (try refChanges(arena, b, a)) |ch| {
        if (std.mem.eql(u8, ch.name, name) or std.mem.eql(u8, ch.name, tomb_name)) continue;
        if (std.mem.startsWith(u8, ch.name, guard_prefix)) continue; // checkClone
        if (std.mem.eql(u8, ch.name, derived)) {
            const n = ch.new orelse continue;
            if (first == null) try report.fail("purge left {s}", .{derived});
            // Rebuilt from scratch: its history forgets the images too.
            const dc = a.commit(n) orelse continue;
            if (dc.parents.len != 0) try report.fail("purge kept the history of {s}", .{derived});
            continue;
        }
        if (ch.new == null and namesPurged(ch.name, id, first == null)) continue;
        try report.fail("purge changed {s}", .{ch.name});
    }
    if (first != null) {
        if (a.ref(derived) == null and b.ref(derived) != null) {
            const n = try a.naive(new_tip.?);
            if (n.attachments.len > 0) try report.fail(
                "purge left {s} without {s}",
                .{ id, derived },
            );
        }
    }
    for (a.clone.refs) |r| if (namesPurged(r.name, id, first == null))
        try report.fail("purge kept {s}", .{r.name});
    // Only merge and push apply every tombstone again (§10): upstream may
    // have brought other purged issues back meanwhile.
    try checkPurgedStay(arena, a, "after purge", id, report);
}

/// Every entry of the parent cache whose tip is still the issue's names the
/// parent the history gives (a canonical UUID), or none.
fn checkParentCache(
    arena: Allocator,
    format: object.ObjectFormat,
    a: World.Clone,
    report: *Report,
) Allocator.Error!void {
    const tip = findRef(a, issuez.engine.parent_cache_ref) orelse return;
    const c = try commands.Clone.init(arena, format, a);
    const blob = c.objects.get(tip) orelse {
        try report.fail("clone '{s}': parent cache points at a missing object", .{a.name});
        return;
    };
    var lines = std.mem.splitScalar(u8, blob.data, '\n');
    _ = lines.next(); // header
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var it = std.mem.splitScalar(u8, line, ' ');
        const id = it.next() orelse continue;
        const entry_tip = it.next() orelse continue;
        const parent_text = it.next() orelse "";
        const number_text = it.next() orelse "";
        const name = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{id});
        const now = c.ref(name) orelse continue;
        if (!std.mem.eql(u8, now, entry_tip)) continue;
        const naive = c.naive(now) catch continue;
        const parent = naive.parentInEffect();
        const want: []const u8 = if (issuez.format.uuid.isCanonical(parent)) parent else "";
        const has_parent = parent_text.len > 0 and parent_text[0] == '=';
        const got: []const u8 = if (has_parent) parent_text[1..] else "";
        if (!std.mem.eql(u8, want, got)) try report.fail(
            "clone '{s}': parent cache says {s} has parent '{s}', history says '{s}'",
            .{ a.name, id, got, want },
        );
        const valid = commands.validNumber(naive.number);
        const want_number: []const u8 = if (valid) naive.number else "-";
        const has_number = number_text.len > 0 and number_text[0] == '#';
        const got_number: []const u8 = if (has_number) number_text[1..] else "?";
        if (!std.mem.eql(u8, want_number, got_number)) try report.fail(
            "clone '{s}': parent cache says {s} has number '{s}', history says '{s}'",
            .{ a.name, id, got_number, want_number },
        );
    }
}

/// Format 1 issues and milestones only use the empty tree.
fn checkEmptyTreeHistory(
    arena: Allocator,
    format: object.ObjectFormat,
    clone: []const u8,
    ref: []const u8,
    tip: World.StoredObject,
    objects: std.StringHashMapUnmanaged(World.StoredObject),
    report: *Report,
) Allocator.Error!void {
    const empty = object.emptyTree(format);
    var stack: std.ArrayList(World.StoredObject) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try stack.append(arena, tip);
    while (stack.pop()) |o| {
        if (o.kind != .commit) {
            try report.fail("clone '{s}': {s} reaches a non-commit object", .{ clone, ref });
            return;
        }
        const c = object.Commit.parse(arena, format, o.data) catch {
            try report.fail("clone '{s}': {s} reaches an undecodable commit", .{ clone, ref });
            return;
        };
        if (!c.tree.eql(empty)) try report.fail(
            "clone '{s}': {s} has a commit with a non-empty tree",
            .{ clone, ref },
        );
        for (c.parents) |p| {
            const hex = try p.hexAlloc(arena);
            const gop = try seen.getOrPut(arena, hex);
            if (gop.found_existing) continue;
            const parent = objects.get(hex) orelse {
                try report.fail("clone '{s}': {s} has missing parent {s}", .{ clone, ref, hex });
                continue;
            };
            try stack.append(arena, parent);
        }
    }
}

fn objectSet(
    arena: Allocator,
    format: object.ObjectFormat,
    clone: World.Clone,
) Allocator.Error!std.StringHashMapUnmanaged(World.StoredObject) {
    var set: std.StringHashMapUnmanaged(World.StoredObject) = .empty;
    for (clone.objects) |o| {
        const oid = object.hashObject(format, o.kind, o.data);
        try set.put(arena, try oid.hexAlloc(arena), o);
    }
    return set;
}

fn findRef(clone: World.Clone, name: []const u8) ?[]const u8 {
    for (clone.refs) |r| if (std.mem.eql(u8, r.name, name)) return r.oid;
    return null;
}

pub const commands = @import("commands.zig");
/// Upstream's merge commits, for the fuzzer. test/interop.zig checks the
/// model against real upstream.
pub const upstream = @import("upstream.zig");

/// Checks `command(before) == after` on clone `clone_name` (the first by
/// default). NoRule when there's no rule for the case yet.
pub fn checkTransition(
    arena: Allocator,
    before: World,
    after: World,
    clone_name: ?[]const u8,
    cmd: Command,
    exit_code: u8,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    // patch.checkMerge says which branches a merge may move.
    const merges_code = cmd == .patch and cmd.patch.sub == .merge;
    try invariants(arena, before, after, !merges_code, report);
    if (before.clones.len != after.clones.len) return;
    const target = if (clone_name) |n| (before.cloneIndex(n) orelse return error.NoRule) else 0;

    // A command touches one clone, plus the remote for push and sync.
    const exempt = syncRemoteIndex(before, target, cmd);
    for (before.clones, after.clones, 0..) |b, a, i| {
        if (i == target or (exempt != null and i == exempt.?)) continue;
        try expectCloneUnchanged(arena, before.format, b, a, report, true);
    }
    const b = before.clones[target];
    const a = after.clones[target];

    if (merges_code) return checkPatchMerge(arena, before, after, target, cmd, exit_code, report);
    if (exit_code != 0) {
        // format.md §6: a retired one's name, or a new one, is free.
        if (cmd == .milestone and cmd.milestone.sub == .create) {
            const cb = try commands.Clone.init(arena, before.format, b);
            try checkNameRefused(cb, cmd.milestone, report);
        }
        // A failed command may leave unreferenced objects, nothing else.
        return expectCloneUnchanged(arena, before.format, b, a, report, false);
    }
    // Every attachment command needs git-lfs.
    const attaches = switch (cmd) {
        .attach, .repair => true,
        .read => |argv| argv.len > 0 and std.mem.eql(u8, argv[0], "attach"),
        else => false,
    };
    if (attaches and !hasGitLfs(b)) try report.fail("{t} succeeded without git-lfs", .{cmd});
    // Fetching bytes may write a derived commit as loose objects, never refs.
    if (attaches and cmd == .read)
        return expectCloneUnchanged(arena, before.format, b, a, report, false);
    // Whether a patch can be merged is asked of git, which writes the trees.
    const merges = cmd == .read and
        (commands.containsText(cmd.read, "show") or commands.containsText(cmd.read, "patch"));
    if (cmd == .read) return expectCloneUnchanged(arena, before.format, b, a, report, !merges);
    const cb = try commands.Clone.init(arena, before.format, b);
    const ca = try commands.Clone.init(arena, after.format, a);
    switch (cmd) {
        .read => unreachable,
        .init => return checkInit(arena, cb, ca, report),
        .create => |x| return checkCreate(arena, after, cb, ca, x, report),
        .comment => |x| return checkComment(arena, after, cb, ca, x, report),
        .state => |x| return checkState(arena, after, cb, ca, x, report),
        .edit => |x| if (x.description.len > 0)
            return checkDescription(arena, after, cb, ca, x, report)
        else
            return checkEdit(arena, after, cb, ca, x, report),
        .merge, .push, .sync => |x| {
            try checkSync(arena, before, after, target, cmd, x, true, null, report);
            if (!x.check) try checkDerivedAfterSync(arena, before, after, target, report);
        },
        .quarantine => |x| return checkResolve(arena, cb, ca, x, report),
        .close, .reopen => |x| return checkState(arena, after, cb, ca, .{
            .id = x.id,
            .state = if (cmd == .close) "closed" else "open",
            .message = x.message,
        }, report),
        .delete, .restore => |x| {
            return checkDeleted(arena, after, cb, ca, cmd == .delete, x, report);
        },
        .comment_event => |x| return checkCommentEvent(arena, after, cb, ca, x, report),
        .milestone => |x| return checkMilestone(arena, after, cb, ca, x, report),
        .attach => |x| return checkAttach(arena, after, cb, ca, x, report),
        .react => |x| return checkReact(arena, after, cb, ca, x, report),
        .purge => |x| return checkPurge(arena, after, cb, ca, x, report),
        .patch => |x| return patch.check(.{
            .arena = arena,
            .world = after,
            .b = cb,
            .a = ca,
            .x = x,
            .report = report,
        }),
        .repair => return checkRepair(arena, cb, ca, report),
    }
}

/// `patch merge`: with a remote it is a merge from there, a push of what
/// the patch needs, and the merge of the code.
fn checkPatchMerge(
    arena: Allocator,
    before: World,
    after: World,
    target: usize,
    cmd: Command,
    exit_code: u8,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const x = cmd.patch;
    const lb = try commands.Clone.init(arena, before.format, before.clones[target]);
    const la = try commands.Clone.init(arena, after.format, after.clones[target]);
    const found = try lb.matching(x.id);
    const n = if (found.len == 1) try lb.naive(lb.ref(found[0]).?) else null;
    if (n == null or !n.?.isPatch()) {
        if (exit_code == 0) try report.fail("merged '{s}', which is no patch", .{x.id});
        return expectCloneUnchanged(arena, before.format, lb.clone, la.clone, report, false);
    }
    var step: patch.Step = .{
        .arena = arena,
        .world = after,
        .cmd = cmd.verb(),
        .lb = lb,
        .la = la,
        .rb = null,
        .ra = null,
        .follows = !x.no_remote and !x.dry_run,
        .complete = exit_code == 0,
        .merge = .{ .id = found[0]["refs/issues/".len..], .x = x },
        .report = report,
    };
    if (x.no_remote) {
        try patch.checkFollowed(step);
    } else {
        const at = syncRemoteIndex(before, target, cmd) orelse return error.NoRule;
        step.rb = try commands.Clone.init(arena, before.format, before.clones[at]);
        step.ra = try commands.Clone.init(arena, after.format, after.clones[at]);
        const sync: command.Sync = .{ .remote = "origin" };
        try checkSync(arena, before, after, target, cmd, sync, step.complete, step, report);
    }
    return patch.checkMerge(step, exit_code);
}

/// The remote is another clone of the world (`remote.<name>.url = sim:<clone>`).
fn checkSync(
    arena: Allocator,
    before: World,
    after: World,
    target: usize,
    which: Command,
    x: command.Sync,
    /// It succeeded: nothing is left undone.
    complete: bool,
    /// Of a `patch merge`.
    merging: ?patch.Step,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const cmd = which.verb();
    const name = x.remote;
    const check_only = x.check;
    const no_fetch = x.no_fetch;
    const pushing = which != .merge;
    const sends = which == .push or which == .sync;
    const lb = try commands.Clone.init(arena, before.format, before.clones[target]);
    const la = try commands.Clone.init(arena, after.format, after.clones[target]);

    // The remote's issues as merge sees them: from the remote clone, or with
    // --no-fetch from the staging refs already here.
    var remote_refs: std.ArrayList(World.Ref) = .empty;
    var ra: ?commands.Clone = null;
    var rb: ?commands.Clone = null;
    if (no_fetch and !pushing) {
        const staging = try std.fmt.allocPrint(arena, "refs/remotes/{s}/issues/", .{name});
        for (lb.clone.refs) |r| if (std.mem.startsWith(u8, r.name, staging)) {
            try remote_refs.append(arena, .{
                .name = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{r.name[staging.len..]}),
                .oid = r.oid,
            });
        };
    } else {
        const url_key = try std.fmt.allocPrint(arena, "remote.{s}.url", .{name});
        var url: ?[]const u8 = null;
        for (before.clones[target].config) |e| if (std.mem.eql(u8, e.key, url_key)) {
            url = e.value;
        };
        const u = url orelse return error.NoRule; // the command can't have succeeded
        if (!std.mem.startsWith(u8, u, "sim:")) return error.NoRule;
        const remote_idx = before.cloneIndex(u["sim:".len..]) orelse return error.NoRule;
        rb = try commands.Clone.init(arena, before.format, before.clones[remote_idx]);
        ra = try commands.Clone.init(arena, after.format, after.clones[remote_idx]);
        for (rb.?.clone.refs) |r| if (std.mem.startsWith(
            u8,
            r.name,
            "refs/issues/",
        )) try remote_refs.append(
            arena,
            r,
        );
    }

    // checkTransition treated the remote like any other clone, so check
    // here only what a remote may do.
    if (!configEqual(before.clones[target], after.clones[target])) try report.fail(
        "{s} changed config",
        .{cmd},
    );

    // Remote issue refs are never deleted or rewound, and only push moves
    // them. A purge is the exception: the tombstone the remote has now
    // allows the delete, or a rewrite to what the oracle's rule gives.
    if (rb) |rbc| for (rbc.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, "refs/issues/")) continue;
        const tomb = try purge.of(ra.?, r.name["refs/issues/".len..]);
        const now = ra.?.ref(r.name) orelse {
            const allowed = pushing and !check_only and tomb != null and tomb.?.issue;
            if (!allowed) try report.fail("{s} deleted remote {s}", .{ cmd, r.name });
            continue;
        };
        if (std.mem.eql(u8, now, r.oid)) continue;
        if (!pushing or check_only) {
            try report.fail("{s} changed remote {s}", .{ cmd, r.name });
        } else if (!try isAncestorIn(ra.?, r.oid, now) and
            !try purgedInto(ra.?, r.oid, now, tomb))
        {
            try report.fail("{s} rewound remote {s}", .{ cmd, r.name });
        }
    };

    // Local issue refs are never deleted or rewound, but for purges.
    // --check changes nothing.
    for (lb.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, "refs/issues/")) continue;
        const tomb = try purge.of(la, r.name["refs/issues/".len..]);
        const now = la.ref(r.name) orelse {
            const allowed = !check_only and tomb != null and tomb.?.issue;
            if (!allowed) try report.fail("{s} deleted local {s}", .{ cmd, r.name });
            continue;
        };
        if (std.mem.eql(u8, now, r.oid)) continue;
        if (check_only) try report.fail("merge --check changed {s}", .{r.name});
        if (!try isAncestorIn(la, r.oid, now) and !try purgedInto(la, r.oid, now, tomb))
            try report.fail("{s} rewound local {s}", .{ cmd, r.name });
    }

    // Push only merges when rejected, so only merge and sync promise to
    // take what the remote has.
    const merges_everything = which != .push and complete;

    // Tombstones are never deleted or rewound, merge and sync take the
    // remote's, and push sends them.
    for (lb.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, purge.prefix)) continue;
        const now = la.ref(r.name) orelse {
            try report.fail("{s} deleted local {s}", .{ cmd, r.name });
            continue;
        };
        if (check_only and !std.mem.eql(u8, now, r.oid))
            try report.fail("merge --check changed {s}", .{r.name});
        if (!try isAncestorIn(la, r.oid, now)) try report.fail("{s} rewound {s}", .{ cmd, r.name });
    }
    if (rb) |rbc| for (rbc.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, purge.prefix)) continue;
        const now = ra.?.ref(r.name) orelse {
            try report.fail("{s} deleted remote {s}", .{ cmd, r.name });
            continue;
        };
        if (!try isAncestorIn(
            ra.?,
            r.oid,
            now,
        )) try report.fail("{s} rewound remote {s}", .{ cmd, r.name });
        if (check_only or !merges_everything) continue;
        if (rbc.commit(r.oid) == null) continue;
        const mine = la.ref(r.name) orelse {
            try report.fail("{s} didn't take tombstone {s}", .{ cmd, r.name });
            continue;
        };
        if (!try isAncestorIn(la, r.oid, mine)) try report.fail(
            "{s}: local {s} doesn't contain the remote's",
            .{ cmd, r.name },
        );
    };
    if (check_only) return;
    if (complete) try checkPurgedStay(arena, la, cmd, null, report);
    if (sends) {
        try checkPurgedStay(arena, ra.?, "the remote", null, report);
        for (la.clone.refs) |r| {
            if (!std.mem.startsWith(u8, r.name, purge.prefix)) continue;
            const remote_now = ra.?.ref(r.name);
            if (remote_now == null or !try isAncestorIn(ra.?, r.oid, remote_now.?))
                try report.fail("{s}: remote lacks local {s}", .{ cmd, r.name });
        }
    }

    try checkPins(arena, lb, la, rb, ra, .{
        .cmd = cmd,
        .remote = name,
        .takes = merges_everything and !no_fetch,
        .sends = sends,
    }, report);
    // What it wrote to patches whose branches moved.
    try patch.checkFollowed(merging orelse .{
        .arena = arena,
        .world = after,
        .cmd = cmd,
        .lb = lb,
        .la = la,
        .rb = rb,
        .ra = ra,
        .follows = !no_fetch,
        .complete = which != .push,
        .report = report,
    });

    // New merge commits have the deterministic shape and restate our own
    // resolution of their parents.
    for (la.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, "refs/issues/")) continue;
        const old = lb.ref(r.name);
        if (old != null and std.mem.eql(u8, old.?, r.oid)) continue;
        try checkNewMerges(arena, la, if (old) |o| o else null, r.oid, report);
    }

    // merge/sync: every issue the remote had is now here and contains the
    // remote tip, unless quarantined for a real reason. Not push.
    const qprefix = try std.fmt.allocPrint(
        arena,
        "refs/issuez-sync/{s}/quarantined/issues/",
        .{name},
    );
    if (merges_everything) for (remote_refs.items) |r| {
        const id = r.name["refs/issues/".len..];
        const qref = try std.fmt.allocPrint(arena, "{s}{s}", .{ qprefix, id });
        if (la.ref(qref) != null) {
            try checkQuarantine(lb, r.name, r.oid, report);
            continue;
        }
        const tomb = try purge.of(la, id);
        if (tomb != null and tomb.?.issue) continue; // checkPurgedStay
        // Applying a tombstone again drops the fetched refs that name the
        // issue (format.md §10): --no-fetch has nothing left to merge.
        if (no_fetch and tomb != null) {
            const staged = try std.fmt.allocPrint(
                arena,
                "refs/remotes/{s}/issues/{s}",
                .{ name, id },
            );
            if (la.ref(staged) == null) continue;
        }
        const local_now = la.ref(r.name) orelse {
            try report.fail("{s}: remote issue {s} missing locally", .{ cmd, id });
            continue;
        };
        // Purged here: what the remote has, purged the same way.
        const want = if (tomb != null and tomb.?.comments.len > 0)
            (try purge.rewrite(la, r.oid, tomb.?.comments)) orelse r.oid
        else
            r.oid;
        if (!try isAncestorIn(la, want, local_now))
            try report.fail("{s}: local {s} doesn't contain the remote tip", .{ cmd, id });
        // A merge written now keeps the number the remote has (format.md §4).
        const before_tip = lb.ref(r.name);
        const wrote = before_tip == null or !std.mem.eql(u8, before_tip.?, local_now);
        const top = la.commit(local_now) orelse continue;
        if (!wrote or top.parents.len != 2) continue;
        if (!std.mem.eql(u8, top.author.name, "git-issue")) continue;
        const has_want = std.mem.eql(u8, top.parents[0].hex().slice(), want) or
            std.mem.eql(u8, top.parents[1].hex().slice(), want);
        if (!has_want) continue;
        const theirs = (try la.naive(want)).number;
        const ours = (try la.naive(local_now)).number;
        if (commands.validNumber(theirs) and !std.mem.eql(u8, ours, theirs))
            try report.fail("{s}: merging {s} lost the remote's number {s}", .{ cmd, id, theirs });
    };

    if (sends) {
        // After a successful push the remote has every non-quarantined local
        // tip.
        for (la.clone.refs) |r| {
            if (!std.mem.startsWith(u8, r.name, "refs/issues/")) continue;
            const id = r.name["refs/issues/".len..];
            if (la.ref(try std.fmt.allocPrint(arena, "{s}{s}", .{ qprefix, id })) != null) continue;
            // It may be further ahead if another clone pushed meanwhile.
            const remote_now = ra.?.ref(r.name);
            if (remote_now == null or !try isAncestorIn(ra.?, r.oid, remote_now.?))
                try report.fail("{s}: remote lacks local tip of {s}", .{ cmd, id });
        }
    }
}

/// Whether pin `name` is on `oid`, the commit it names, and the patch in
/// `c` records that as a revision.
fn isPinned(c: commands.Clone, name: []const u8, oid: []const u8) Allocator.Error!bool {
    const rest = name[pin_prefix.len..];
    const slash = std.mem.findScalar(u8, rest, '/') orelse return false;
    if (!std.mem.eql(u8, rest[slash + 1 ..], oid) or c.commit(oid) == null) return false;
    const issue = try std.fmt.allocPrint(c.arena, "refs/issues/{s}", .{rest[0..slash]});
    const n = c.naive(c.ref(issue) orelse return false) catch return false;
    if (!n.isPatch()) return false;
    for (n.revisions) |r| {
        if (std.mem.eql(u8, std.mem.sliceTo(r, ' '), oid)) return true;
    } else return false;
}

/// The pins in effect: those `c`'s patches record, by name.
pub fn pinsOf(arena: Allocator, c: commands.Clone) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (c.clone.refs) |r| if (std.mem.startsWith(u8, r.name, pin_prefix) and
        try isPinned(c, r.name, r.oid)) try out.append(arena, r.name);
    return out.items;
}

const PinRules = struct {
    cmd: []const u8,
    remote: []const u8,
    /// Merges what the remote has now, and pushes what is here.
    takes: bool,
    sends: bool,
};

/// Pins never move and go only with a purge (format.md §12). A sync adds
/// those of revisions the patches have, on either side, and nothing else.
fn checkPins(
    arena: Allocator,
    lb: commands.Clone,
    la: commands.Clone,
    rb: ?commands.Clone,
    ra: ?commands.Clone,
    rules: PinRules,
    report: *Report,
) Allocator.Error!void {
    const sides = [_]struct { ?commands.Clone, ?commands.Clone, []const u8 }{
        .{ lb, la, "local" }, .{ rb, ra, "remote" },
    };
    for (sides) |side| {
        const b = side[0] orelse continue;
        const a = side[1].?;
        for (try refChanges(arena, b, a)) |ch| {
            if (std.mem.startsWith(u8, ch.name, draft_prefix) and ch.new != null)
                try report.fail("{s} wrote {s} {s}", .{ rules.cmd, side[2], ch.name });
            if (!std.mem.startsWith(u8, ch.name, pin_prefix) and
                !std.mem.startsWith(u8, ch.name, draft_prefix)) continue;
            const new = ch.new orelse {
                var id = std.mem.splitScalar(u8, ch.name, '/');
                for (0..2) |_| _ = id.next();
                const t = try purge.of(a, id.next().?);
                if (t == null or !t.?.issue)
                    try report.fail("{s} deleted {s} {s}", .{ rules.cmd, side[2], ch.name });
                continue;
            };
            if (ch.old != null) {
                try report.fail("{s} moved {s} {s}", .{ rules.cmd, side[2], ch.name });
            } else if (std.mem.startsWith(u8, ch.name, pin_prefix) and
                !try isPinned(a, ch.name, new) and !try isPinned(la, ch.name, new))
            {
                try report.fail("{s} added {s} {s}, no revision", .{
                    rules.cmd, side[2], ch.name,
                });
            }
        }
    }
    if (rules.takes) for (rb.?.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, pin_prefix)) continue;
        if (rb.?.commit(r.oid) == null) continue;
        if (la.ref(r.name) != null) continue;
        // `la` may lack the commit: that is the point.
        const rest = r.name[pin_prefix.len..];
        const id = std.mem.sliceTo(rest, '/');
        const issue = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{id});
        const n = la.naive(la.ref(issue) orelse continue) catch continue;
        if (!n.isPatch() or !std.mem.endsWith(u8, r.name, r.oid)) continue;
        for (n.revisions) |x| if (std.mem.startsWith(u8, x, r.oid))
            try report.fail("{s} left the remote's {s} there", .{ rules.cmd, r.name });
    };
    if (rules.sends) for (try pinsOf(arena, la)) |pin| {
        const id = std.mem.sliceTo(pin[pin_prefix.len..], '/');
        const marker = try std.fmt.allocPrint(
            arena,
            "refs/issuez-sync/{s}/quarantined/issues/{s}",
            .{ rules.remote, id },
        );
        if (la.ref(marker) != null) continue;
        if (ra.?.ref(pin) == null) try report.fail("{s}: remote lacks {s}", .{ rules.cmd, pin });
    };
}

/// Checks every merge commit added on top of `old`, or in the whole
/// history.
fn checkNewMerges(
    arena: Allocator,
    c: commands.Clone,
    old: ?[]const u8,
    tip: []const u8,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    var stack: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try stack.append(arena, tip);
    while (stack.pop()) |hex| {
        if (old != null and (std.mem.eql(
            u8,
            hex,
            old.?,
        ) or try isAncestorIn(c, hex, old.?))) continue;
        if ((try seen.getOrPut(arena, hex)).found_existing) continue;
        const cm = c.commit(hex) orelse return error.NoRule;
        for (cm.parents) |p| try stack.append(arena, try p.hexAlloc(arena));
        if (cm.parents.len != 2) continue;
        if (!std.mem.eql(u8, cm.author.name, "git-issue")) continue; // not ours (e.g. upstream)
        const p0 = cm.parents[0].hex();
        const p1 = cm.parents[1].hex();
        // A purge's rewrite keeps the parents in their order.
        const rewritten = trailers.lastValue(
            try commands.trailersOf(arena, cm.message),
            "X-Rewritten-From",
        ) != null;
        if (!rewritten and std.mem.order(u8, p0.slice(), p1.slice()) != .lt) try report.fail(
            "merge {s}: parents not sorted",
            .{hex[0..7]},
        );
        if (!std.mem.eql(
            u8,
            cm.author.email,
            "git-issue@invalid",
        ) or cm.author.tz_offset_minutes != 0)
            try report.fail("merge {s}: wrong identity", .{hex[0..7]});
        const t0 = c.commit(p0.slice()).?.committer.time;
        const t1 = c.commit(p1.slice()).?.committer.time;
        // A rewrite keeps the date, and a parent may have been a merge it
        // dropped, which was later than what replaced it.
        const latest = @max(t0, t1);
        const on_time = if (rewritten) cm.author.time >= latest else cm.author.time == latest;
        if (!on_time or cm.committer.time != cm.author.time)
            try report.fail("merge {s}: time is not the latest parent's", .{hex[0..7]});
        // The oracle's own resolution of the two parents.
        const n = try c.naiveAt(&.{
            try arena.dupe(u8, p0.slice()),
            try arena.dupe(u8, p1.slice()),
        });
        var want = try commands.restatedBy(arena, n);
        var block = try commands.trailersOf(arena, cm.message);
        // A purge's rewrite adds its own trailer, nothing else.
        if (rewritten) {
            var kept: std.ArrayList(commands.Trailer) = .empty;
            for (block.trailers) |t| if (!std.ascii.eqlIgnoreCase(t.key, "X-Rewritten-From"))
                try kept.append(arena, t);
            block.trailers = kept.items;
        }
        // A set: the oracle doesn't model member order, nor so which
        // assignee stands for a newest `Assignee` that isn't one.
        if (trailers.lastValue(block, "Assignee")) |got| {
            if (n.assignee_any and commands.isAssignee(n, got)) for (want.items) |*t| {
                if (std.mem.eql(u8, t.key, "Assignee")) t.value = got;
            };
        }
        if (trailers.lastValue(block, "X-Blocked-By")) |got| {
            if (sameMembers(try splitSet(arena, got), n.blocked_by)) for (want.items) |*t| {
                if (std.mem.eql(u8, t.key, "X-Blocked-By")) t.value = got;
            };
        }
        // The one trailer that isn't the resolution: the number the remote
        // had, which is one parent's.
        if (trailers.lastValue(block, "X-Number")) |kept| {
            const n0 = (try c.naive(p0.slice())).number;
            const n1 = (try c.naive(p1.slice())).number;
            // A rewrite keeps it, though the merge that gave a parent it may be gone.
            const a_parents = std.mem.eql(u8, kept, n0) or std.mem.eql(u8, kept, n1);
            if (!rewritten and !a_parents) try report.fail(
                "merge {s}: restated number {s}, neither parent's",
                .{ hex[0..7], kept },
            );
            if (std.mem.eql(u8, kept, n.number)) try report.fail(
                "merge {s}: restated the number {s} it resolved to",
                .{ hex[0..7], kept },
            );
            try want.append(arena, .{ .key = "X-Number", .value = kept });
        }
        try expectBlock(report, "merge", block, want.items);
        // Restating changes nothing: the merge reads as its parents do.
        if (!sameNaive(try c.naive(hex), n)) try report.fail(
            "merge {s}: restating changed the resolved fields",
            .{hex[0..7]},
        );
    }
}

/// Every field the merge restates, compared as written.
fn sameNaive(a: commands.NaiveIssue, b: commands.NaiveIssue) bool {
    const eql = std.mem.eql;
    const scalars = [_][2][]const u8{
        .{ a.state, b.state },
        .{ a.title, b.title },
        .{ a.priority, b.priority },
        .{ a.milestone, b.milestone },
        .{ a.parent, b.parent },
        .{ a.start, b.start },
        .{ a.due, b.due },
        .{ a.estimate, b.estimate },
        .{ a.workflow, b.workflow },
        .{ a.rank, b.rank },
        .{ a.milestone_id, b.milestone_id },
        .{ a.milestone_mode, b.milestone_mode },
        .{ a.deleted, b.deleted },
    };
    for (scalars) |s| if (!eql(u8, s[0], s[1])) return false;
    const same_assignee = if (a.assignee_any)
        b.assignee_any and sameMembers(a.assignees, b.assignees)
    else
        commands.isAssignee(b, a.assignee);
    return same_assignee and sameMembers(a.labels, b.labels) and
        sameMembers(a.blocked_by, b.blocked_by);
}

/// Same members, in any order. Members are unique.
pub fn sameMembers(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    outer: for (a) |x| {
        for (b) |y| if (std.mem.eql(u8, x, y)) continue :outer;
        return false;
    }
    return true;
}

pub fn splitSet(arena: Allocator, value: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, value, ',');
    while (it.next()) |m| {
        const t = std.mem.trim(u8, m, " \t");
        if (t.len > 0) try out.append(arena, t);
    }
    return out.items;
}

/// Only unrelated histories, or a remote that lost what we merged before,
/// justify a quarantine.
fn checkQuarantine(
    local: commands.Clone,
    name: []const u8,
    remote_tip: []const u8,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const local_tip = local.ref(name) orelse return; // nothing local: only invalid issues qualify
    // With shared history only a rewrite does, and then neither tip can
    // contain the other: a fast-forward merges, and a remote reset to a tip
    // the local issue has loses nothing.
    if (!try sharesHistory(local, local_tip, remote_tip)) return;
    if (try isAncestorIn(local, local_tip, remote_tip))
        try report.fail("quarantined {s} although it fast-forwards", .{name});
    if (try isAncestorIn(local, remote_tip, local_tip))
        try report.fail("quarantined {s} although the local issue has the remote tip", .{name});
}

fn sharesHistory(c: commands.Clone, a: []const u8, b: []const u8) Allocator.Error!bool {
    const ancestors_a = try c.reach(a);
    const ancestors_b = try c.reach(b);
    var it = ancestors_a.keyIterator();
    while (it.next()) |k| if (ancestors_b.contains(k.*)) return true;
    return false;
}

/// `now` contains `old` rewritten by the tombstone's purged comments.
fn purgedInto(
    c: commands.Clone,
    old: []const u8,
    now: []const u8,
    tomb: ?purge.Tomb,
) Allocator.Error!bool {
    const t = tomb orelse return false;
    if (t.comments.len == 0) return false;
    const want = (try purge.rewrite(c, old, t.comments)) orelse return false;
    return isAncestorIn(c, want, now);
}

pub fn isAncestorIn(
    c: commands.Clone,
    ancestor: []const u8,
    descendant: []const u8,
) Allocator.Error!bool {
    if (std.mem.eql(u8, ancestor, descendant)) return true;
    const set = try c.reach(descendant);
    return set.contains(ancestor);
}

/// The clone `push` and `sync <remote>` may change.
fn syncRemoteIndex(world: World, target: usize, cmd: Command) ?usize {
    const name = switch (cmd) {
        .push, .sync => |x| x.remote,
        .patch => |x| if (x.sub == .merge and !x.no_remote) "origin" else return null,
        else => return null,
    };
    var key_buf: [300]u8 = undefined;
    const key = std.fmt.bufPrint(&key_buf, "remote.{s}.url", .{name}) catch return null;
    for (world.clones[target].config) |e| if (std.mem.eql(u8, e.key, key)) {
        if (!std.mem.startsWith(u8, e.value, "sim:")) return null;
        return world.cloneIndex(e.value["sim:".len..]);
    };
    return null;
}

pub const RefChange = struct { name: []const u8, old: ?[]const u8, new: ?[]const u8 };

pub fn refChanges(
    arena: Allocator,
    b: commands.Clone,
    a: commands.Clone,
) Allocator.Error![]const RefChange {
    var out: std.ArrayList(RefChange) = .empty;
    for (a.clone.refs) |r| {
        if (std.mem.startsWith(u8, r.name, guard_prefix)) continue;
        if (std.mem.startsWith(u8, r.name, cache_prefix)) continue;
        const old = b.ref(r.name);
        if (old == null or !std.mem.eql(u8, old.?, r.oid)) try out.append(
            arena,
            .{ .name = r.name, .old = old, .new = r.oid },
        );
    }
    for (b.clone.refs) |r| if (a.ref(r.name) == null and
        !std.mem.startsWith(u8, r.name, cache_prefix)) try out.append(
        arena,
        .{ .name = r.name, .old = r.oid, .new = null },
    );
    return out.items;
}

/// Sync quarantines issues and milestones alike.
const synced_namespaces = [_][]const u8{ "issues", "milestones" };

/// Whether an issue or milestone matching `prefix` is quarantined and that
/// remote version was already kept.
fn alreadyKept(
    arena: Allocator,
    b: commands.Clone,
    remote: []const u8,
    prefix: []const u8,
) Allocator.Error!bool {
    for (synced_namespaces) |ns| {
        const qprefix = try std.fmt.allocPrint(
            arena,
            "refs/issuez-sync/{s}/quarantined/{s}/",
            .{ remote, ns },
        );
        for (b.clone.refs) |r| {
            if (!std.mem.startsWith(u8, r.name, qprefix)) continue;
            const id = r.name[qprefix.len..];
            if (!std.mem.startsWith(u8, id, prefix)) continue;
            const kept = b.ref(try std.fmt.allocPrint(
                arena,
                "refs/issuez-sync/{s}/kept/{s}/{s}",
                .{ remote, ns, id },
            )) orelse continue;
            if (std.mem.eql(u8, kept, r.oid)) return true;
        }
    }
    return false;
}

/// Only the one quarantined issue's refs change. Accepting moves the local
/// issue to the refused tip and keeps the old one in `replaced/.../<tip>`,
/// keeping never touches the local issue.
fn checkResolve(
    arena: Allocator,
    b: commands.Clone,
    a: commands.Clone,
    x: command.Quarantine,
    report: *Report,
) Allocator.Error!void {
    const r = x.remote;
    const accept = x.accept;

    var id: ?SyncedId = null;
    for (try refChanges(arena, b, a)) |ch| {
        const this = issueIdOf(ch.name, r) orelse {
            try report.fail("quarantine changed unrelated ref {s}", .{ch.name});
            continue;
        };
        if (id) |seen| {
            const same = std.mem.eql(u8, seen.id, this.id) and std.mem.eql(u8, seen.ns, this.ns);
            if (!same) try report.fail("quarantine changed two issues", .{});
        } else id = this;
    }
    const resolved = id orelse {
        // Keeping a remote version that is already kept is a no-op.
        if (!accept and try alreadyKept(arena, b, r, x.id)) return;
        return report.fail("quarantine changed nothing", .{});
    };
    const which = resolved.id;
    const ns = resolved.ns;
    const marker = b.ref(try std.fmt.allocPrint(
        arena,
        "refs/issuez-sync/{s}/quarantined/{s}/{s}",
        .{ r, ns, which },
    )) orelse
        return report.fail("quarantine resolved {s}, which wasn't quarantined", .{which});
    const issue_ref = try std.fmt.allocPrint(arena, "refs/{s}/{s}", .{ ns, which });
    const local_before = b.ref(issue_ref);
    const local_after = a.ref(issue_ref);
    if (accept) {
        if (local_after == null or !std.mem.eql(u8, local_after.?, marker))
            try report.fail("--accept-remote: {s} is not the remote tip", .{which});
        if (local_before) |old| {
            const backup = a.ref(try std.fmt.allocPrint(
                arena,
                "refs/issuez-sync/{s}/replaced/{s}/{s}/{s}",
                .{ r, ns, which, old },
            ));
            if (backup == null or !std.mem.eql(u8, backup.?, old))
                try report.fail("--accept-remote: old local tip of {s} not kept", .{which});
        }
    } else {
        const same = if (local_before) |old|
            local_after != null and std.mem.eql(u8, old, local_after.?)
        else
            local_after == null;
        if (!same) try report.fail("--keep-local changed the local issue {s}", .{which});
    }
}

const SyncedId = struct { ns: []const u8, id: []const u8 };

/// When the ref is an issue's or a milestone's, or one of its sync records
/// for `remote`.
fn issueIdOf(name: []const u8, remote: []const u8) ?SyncedId {
    inline for (synced_namespaces) |ns| {
        const own = "refs/" ++ ns ++ "/";
        if (std.mem.startsWith(u8, name, own)) return .{ .ns = ns, .id = name[own.len..] };
    }
    const sync_prefix = "refs/issuez-sync/";
    if (!std.mem.startsWith(u8, name, sync_prefix)) return null;
    const rest = name[sync_prefix.len..];
    if (!std.mem.startsWith(u8, rest, remote) or rest.len <= remote.len or rest[remote.len] != '/')
        return null;
    // `<record>/<ns>/<id>`, or `replaced/<ns>/<id>/<tip>`
    var parts = std.mem.splitScalar(u8, rest[remote.len + 1 ..], '/');
    _ = parts.next() orelse return null;
    const ns = parts.next() orelse return null;
    const id = parts.next() orelse return null;
    for (synced_namespaces) |known| if (std.mem.eql(u8, ns, known)) return .{
        .ns = known,
        .id = id,
    };
    return null;
}

pub fn configEqual(b: World.Clone, a: World.Clone) bool {
    if (b.config.len != a.config.len) return false;
    for (b.config, a.config) |x, y| {
        if (!std.mem.eql(u8, x.key, y.key) or !std.mem.eql(u8, x.value, y.value)) return false;
    }
    return true;
}

fn checkInit(
    arena: Allocator,
    b: commands.Clone,
    a: commands.Clone,
    report: *Report,
) Allocator.Error!void {
    if ((try refChanges(arena, b, a)).len != 0) try report.fail("init changed refs", .{});
    // Only remote.<name>.fetch entries may be added or removed.
    for (a.clone.config) |e| if (!containsEntry(b.clone.config, e) and !isFetchKey(e.key))
        try report.fail("init added config '{s}'", .{e.key});
    for (b.clone.config) |e| if (!containsEntry(a.clone.config, e) and !isFetchKey(e.key))
        try report.fail("init removed config '{s}'", .{e.key});
    for (a.clone.config) |e| if (isFetchKey(e.key) and !containsEntry(b.clone.config, e)) {
        // And only the staging refspecs may be added.
        const remote = e.key["remote.".len .. e.key.len - ".fetch".len];
        var ok = false;
        for ([_][]const u8{ "issues", "milestones", "attachments", "patches" }) |ns| {
            const expected = try std.fmt.allocPrint(
                arena,
                "+refs/{s}/*:refs/remotes/{s}/{s}{s}/*",
                // refs/remotes/<remote>/patches/ may be the remote's branches.
                .{ ns, remote, if (std.mem.eql(u8, ns, "patches")) "issuez-" else "", ns },
            );
            if (std.mem.eql(u8, e.value, expected)) ok = true;
        }
        if (!ok) try report.fail(
            "init added unexpected refspec '{s}'",
            .{e.value},
        );
    };
}

fn isFetchKey(key: []const u8) bool {
    return std.mem.startsWith(u8, key, "remote.") and std.mem.endsWith(u8, key, ".fetch");
}

fn containsEntry(list: []const World.ConfigEntry, e: World.ConfigEntry) bool {
    for (list) |x| if (std.mem.eql(u8, x.key, e.key) and std.mem.eql(
        u8,
        x.value,
        e.value,
    )) return true;
    return false;
}

fn checkCreate(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.Create,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    if (!configEqual(b.clone, a.clone)) try report.fail("create changed config", .{});
    const changes = try refChanges(arena, b, a);
    if (changes.len != 1 or changes[0].old != null or changes[0].new == null) {
        try report.fail("create must add exactly one ref (changed {d})", .{changes.len});
        return;
    }
    const name = changes[0].name;
    if (!std.mem.startsWith(u8, name, "refs/issues/")) return report.fail(
        "create wrote {s}",
        .{name},
    );
    const id = name["refs/issues/".len..];
    if (!isV4Uuid(id)) try report.fail("create used a non-v4 UUID: {s}", .{id});
    const c = a.commit(changes[0].new.?) orelse return report.fail(
        "create: ref points at a non-commit",
        .{},
    );
    if (c.parents.len != 0) try report.fail("create: root commit has parents", .{});
    if (!c.tree.eql(object.emptyTree(world.format))) try report.fail("create: non-empty tree", .{});
    try checkIdentity(world, c, report);
    const resolved = (try commands.resolveExt(
        arena,
        b,
        x.ext,
        x.milestone,
        null,
    )) orelse return report.fail(
        "create succeeded with a reference, date, estimate, workflow state or milestone " ++
            "the oracle rejects",
        .{},
    );
    const expected = try commands.expectedCreateMessage(arena, x, resolved);
    if (!std.mem.eql(u8, c.message, expected))
        try report.fail("create wrote message\n{s}\nexpected\n{s}", .{ c.message, expected });
    for (x.fields) |f| if (!commands.hostFieldOk(f))
        try report.fail("create succeeded with field '{s}'", .{f});
    for (x.more_assignees) |e| if (hasComma(e))
        try report.fail("create succeeded with assignee '{s}'", .{e});
    if (x.assignee) |e| if (hasComma(e))
        try report.fail("create succeeded with assignee '{s}'", .{e});
}

/// A set's separator (format.md §3): an assignee or a ref can't have one.
pub fn hasComma(v: []const u8) bool {
    return std.mem.findScalar(u8, v, ',') != null;
}

/// The one commit `cmd` must have added on top of issue `id`: a single
/// parent, the empty tree, the world identity. Null after reporting why not.
fn appendCommit(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    cmd: []const u8,
    id: []const u8,
    report: *Report,
) Allocator.Error!?object.Commit {
    if (!configEqual(b.clone, a.clone)) try report.fail("{s} changed config", .{cmd});
    const matches = try b.matching(id);
    if (matches.len != 1) {
        try report.fail(
            "{s} succeeded although '{s}' matches {d} issues",
            .{ cmd, id, matches.len },
        );
        return null;
    }
    const changes = try refChanges(arena, b, a);
    if (changes.len != 1 or !std.mem.eql(
        u8,
        changes[0].name,
        matches[0],
    ) or changes[0].new == null) {
        try report.fail("{s} must advance exactly {s}", .{ cmd, matches[0] });
        return null;
    }
    const c = a.commit(changes[0].new.?) orelse {
        try report.fail("{s}: new tip is not a commit", .{cmd});
        return null;
    };
    if (c.parents.len != 1 or !std.mem.eql(u8, c.parents[0].hex().slice(), changes[0].old.?)) {
        try report.fail("{s}: new commit's parent is not the previous tip", .{cmd});
        return null;
    }
    if (!c.tree.eql(object.emptyTree(world.format))) try report.fail("{s}: non-empty tree", .{cmd});
    try checkIdentity(world, c, report);
    return c;
}

/// A write that wrote nothing: fine only when all it asked for is
/// already so. True when nothing was written.
fn checkSkipped(
    arena: Allocator,
    b: commands.Clone,
    a: commands.Clone,
    cmd: []const u8,
    id: []const u8,
    want: []const commands.Trailer,
    report: *Report,
) Allocator.Error!bool {
    if ((try refChanges(arena, b, a)).len != 0) return false;
    if (!configEqual(b.clone, a.clone)) try report.fail("{s} changed config", .{cmd});
    const name = (try targetRef(b, id, report, cmd)) orelse return true;
    const restated = b.restates(b.ref(name).?, want) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoRule => {
            try report.skip("a write that wrote nothing, which the oracle can't judge");
            return true;
        },
    };
    if (!restated) try report.fail("{s} wrote nothing, but changes the issue", .{cmd});
    return true;
}

fn checkComment(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.Comment,
    report: *Report,
) Allocator.Error!void {
    if (x.paragraphs.len == 0) return report.fail("comment without text succeeded", .{});
    const c = (try appendCommit(arena, world, b, a, "comment", x.id, report)) orelse return;
    const block = try commands.trailersOf(arena, c.message);
    const provenance = try commands.originalTrailers(arena, x.original_author, x.original_id);
    // Only provenance, if any: the text is the comment.
    try expectBlock(report, "comment", block, provenance);
    const text = try std.mem.join(arena, "\n\n", x.paragraphs);
    const want = try commands.contentLines(arena, text);
    const got = if (provenance.len > 0)
        try commands.textLines(arena, c.message)
    else
        try commands.contentLines(arena, c.message);
    if (!sameLines(want, got)) try report.fail("comment text differs:\n{s}", .{c.message});
}

pub fn checkState(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.State,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    if (x.comment.len > 0 and x.message != null) return report.fail(
        "state with -c and -m succeeded",
        .{},
    );
    const name = (try targetRef(b, x.id, report, "state")) orelse return;
    const previous = try b.naive(b.ref(name).?);
    const want = try commands.expectedStateTrailers(arena, b, x, previous);
    if (x.comment.len == 0 and try checkSkipped(arena, b, a, "state", x.id, want, report)) return;
    const c = (try appendCommit(arena, world, b, a, "state", x.id, report)) orelse return;
    const block = try commands.trailersOf(arena, c.message);
    try expectBlock(report, "state", block, want);
    try expectSubject(arena, report, "state", x.message, c.message);
    try expectCommentText(arena, report, "state", x.comment, c.message);
}

/// A comment in a commit with fields: the commit's text is the comment.
fn expectCommentText(
    arena: Allocator,
    report: *Report,
    cmd: []const u8,
    paragraphs: []const []const u8,
    message: []const u8,
) Allocator.Error!void {
    if (paragraphs.len == 0) return;
    const want = try commands.contentLines(arena, try std.mem.join(arena, "\n\n", paragraphs));
    const got = try commands.textLines(arena, message);
    if (!sameLines(
        want,
        got,
    )) try report.fail("{s}: comment text differs:\n{s}", .{ cmd, message });
}

fn checkEdit(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.Edit,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    if (x.comment.len > 0 and x.description.len > 0)
        return report.fail("edit with -c and --description succeeded", .{});
    if (x.state == null and x.fixed_by != null) return report.fail(
        "--fixed-by without --state succeeded",
        .{},
    );
    for (x.fields) |f| if (!commands.hostFieldOk(f))
        return report.fail("edit succeeded with field '{s}'", .{f});
    for (x.add_refs) |r| {
        const bad = !issuez.format.fields.isRefName(r) or hasComma(r);
        if (bad) return report.fail("edit succeeded with --add-ref '{s}'", .{r});
    }
    if (x.ref) |r| if (hasComma(r)) return report.fail("edit succeeded with --ref '{s}'", .{r});
    for (x.add_assignees) |e| if (hasComma(e))
        return report.fail("edit succeeded with assignee '{s}'", .{e});
    if (x.assignee) |e| if (hasComma(e))
        return report.fail("edit succeeded with assignee '{s}'", .{e});
    if (x.comment.len == 0 and (try refChanges(arena, b, a)).len == 0) {
        const name = (try targetRef(b, x.id, report, "edit")) orelse return;
        const previous = try b.naive(b.ref(name).?);
        const resolved = (try commands.resolveExt(arena, b, x.ext, x.milestone, previous)) orelse
            return report.fail("edit succeeded with values the oracle rejects", .{});
        const want = try commands.expectedEditTrailers(arena, b, x, resolved, previous);
        _ = try checkSkipped(arena, b, a, "edit", x.id, want, report);
        return;
    }
    const c = (try appendCommit(arena, world, b, a, "edit", x.id, report)) orelse return;
    try expectCommentText(arena, report, "edit", x.comment, c.message);
    const previous = try b.naive(c.parents[0].hex().slice());
    const resolved = (try commands.resolveExt(
        arena,
        b,
        x.ext,
        x.milestone,
        previous,
    )) orelse return report.fail(
        "edit succeeded with a reference, date, estimate, workflow state or milestone " ++
            "the oracle rejects",
        .{},
    );
    try expectBlock(
        report,
        "edit",
        try commands.trailersOf(arena, c.message),
        try commands.expectedEditTrailers(arena, b, x, resolved, previous),
    );
}

/// Subjects the CLI picks itself ("Close issue") are its own business. A
/// message the user gave has to be the subject.
pub fn expectSubject(
    arena: Allocator,
    report: *Report,
    cmd: []const u8,
    given: ?[]const u8,
    message: []const u8,
) Allocator.Error!void {
    const text = given orelse return;
    const want = try commands.subjectOf(arena, text);
    const got = try commands.subjectOf(arena, message);
    if (!std.mem.eql(u8, want, got))
        try report.fail("{s}: subject '{s}', expected '{s}'", .{ cmd, got, want });
}

/// What follows the subject: the body and the trailers.
pub fn afterSubject(message: []const u8) []const u8 {
    const at = std.mem.find(u8, message, "\n\n") orelse return "";
    return message[at + 2 ..];
}

/// Reads change nothing. Writes touch refs/milestones/*, with the exact
/// root message on create and the status trailer otherwise; a rename also
/// restates `Milestone` on the issues that link it (format.md §6).
fn checkMilestone(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.Milestone,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const sub = @tagName(x.sub);
    const all = try refChanges(arena, b, a);
    var list: std.ArrayList(RefChange) = .empty;
    var issues: std.ArrayList(RefChange) = .empty;
    for (all) |ch| {
        if (std.mem.startsWith(u8, ch.name, "refs/milestones/")) {
            try list.append(arena, ch);
        } else if (x.sub == .edit and x.new_name != null and
            std.mem.startsWith(u8, ch.name, "refs/issues/"))
        {
            try issues.append(arena, ch);
        } else try report.fail("milestone {s} changed {s}", .{ sub, ch.name });
    }
    const changes = list.items;
    if (x.new_name) |name| if (changes.len == 1) {
        const id = changes[0].name["refs/milestones/".len..];
        try checkRestated(arena, world, b, a, id, name, issues.items, report);
    };
    if (changes.len != 1) {
        // A no-op ("already completed") writes nothing, anything else one ref.
        if (changes.len > 1)
            try report.fail("milestone {s} changed {d} refs", .{ sub, changes.len });
        return;
    }
    const ch = changes[0];
    const new = ch.new orelse return report.fail("milestone {s} deleted a ref", .{sub});
    const c = a.commit(new) orelse return report.fail("milestone: ref points at a non-commit", .{});
    try checkIdentity(world, c, report);
    if (!c.tree.eql(object.emptyTree(world.format)))
        try report.fail("milestone: non-empty tree", .{});
    try checkNameFree(b, x, ch.name["refs/milestones/".len..], report);
    if (x.sub == .create) {
        if (ch.old != null) return report.fail("milestone create moved an existing ref", .{});
        if (!isV4Uuid(ch.name["refs/milestones/".len..]))
            try report.fail("milestone: bad UUID", .{});
        // Body and trailers of the root message. The subject is the CLI's.
        var w: std.Io.Writer.Allocating = .init(arena);
        const ww = &w.writer;
        const d = std.mem.trimEnd(u8, x.message orelse "", " \t\r\n");
        if (d.len > 0) ww.print("{s}\n\n", .{d}) catch return error.OutOfMemory;
        ww.print("Name: {s}\n", .{x.name}) catch return error.OutOfMemory;
        if (x.due) |v| ww.print("X-Due-Date: {s}\n", .{v}) catch return error.OutOfMemory;
        ww.writeAll("X-Milestone-Status: open\nFormat-Version: 1\n") catch return error.OutOfMemory;
        if (!std.mem.eql(u8, w.written(), afterSubject(c.message)))
            try report.fail(
                "milestone create wrote\n{s}\nexpected after the subject\n{s}",
                .{ c.message, w.written() },
            );
        return;
    }
    const status: ?[]const u8 = switch (x.sub) {
        .complete => "completed",
        .retire => "retired",
        .reopen => "open",
        .create, .edit => null,
    };
    if (status) |s| {
        const block = try commands.trailersOf(arena, c.message);
        const want = [_]commands.Trailer{.{ .key = "X-Milestone-Status", .value = s }};
        try expectBlock(report, "milestone", block, &want);
        if (c.parents.len != 1 or !std.mem.eql(u8, c.parents[0].hex().slice(), ch.old.?))
            try report.fail("milestone {s}: not one commit on the old tip", .{sub});
    }
}

/// format.md §6, the other way: a create refused while no milestone that
/// isn't retired has its name was refused for nothing.
fn checkNameRefused(
    b: commands.Clone,
    x: command.Milestone,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    // Refused for its own reasons: a name or a date that isn't one.
    if (x.due != null or x.message != null) return;
    const name = std.mem.trim(u8, x.name, " \t");
    if (name.len == 0 or name.len != x.name.len) return;
    for (name) |ch| if (ch < 0x20 or ch == 0x7f) return;
    for (try b.milestones()) |m| {
        if (!std.mem.eql(u8, m.status, "retired") and std.mem.eql(u8, m.name, name)) return;
    }
    return report.fail("milestone create refused the free name '{s}'", .{name});
}

/// format.md §6: a milestone that isn't retired takes no name another one
/// that isn't retired has, byte for byte, when it is made, renamed, or
/// brought back from retired. One that has it already (clones merged) may
/// keep it.
fn checkNameFree(
    b: commands.Clone,
    x: command.Milestone,
    id: []const u8,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const eql = std.mem.eql;
    const all = try b.milestones();
    const was: ?commands.NaiveMilestone = for (all) |m| {
        if (eql(u8, m.id, id)) break m;
    } else null;
    const name = if (x.sub == .create) x.name else x.new_name orelse
        (if (was) |w| w.name else return);
    const status = switch (x.sub) {
        .create, .reopen => "open",
        .complete => "completed",
        .retire => "retired",
        .edit => if (was) |w| w.status else return,
    };
    if (eql(u8, status, "retired")) return;
    if (was) |w| if (!eql(u8, w.status, "retired") and eql(u8, w.name, name)) return;
    for (all) |m| {
        if (eql(u8, m.id, id) or eql(u8, m.status, "retired") or !eql(u8, m.name, name)) continue;
        return report.fail("milestone {t} succeeded with the name '{s}' of milestone {s}", .{
            x.sub,
            name,
            m.id,
        });
    }
}

/// A rename's restatements: one `Rename milestone` commit with exactly
/// `Milestone: <name>` on each issue that links milestone `id` and has
/// another name written, and on no other.
fn checkRestated(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    id: []const u8,
    name: []const u8,
    changes: []const RefChange,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    for (changes) |ch| {
        const old = ch.old orelse return report.fail("milestone rename created {s}", .{ch.name});
        const new = ch.new orelse return report.fail("milestone rename deleted {s}", .{ch.name});
        const before = b.naive(old) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.NoRule,
        };
        if (!std.mem.eql(u8, before.milestone_id, id))
            try report.fail("milestone rename wrote {s}, which doesn't link it", .{ch.name});
        const c = a.commit(new) orelse return report.fail("rename: not a commit", .{});
        try checkIdentity(world, c, report);
        if (c.parents.len != 1 or !std.mem.eql(u8, c.parents[0].hex().slice(), old))
            try report.fail("rename of {s}: not one commit on the old tip", .{ch.name});
        const subject = try commands.subjectOf(arena, c.message);
        if (!std.mem.eql(u8, subject, "Rename milestone"))
            try report.fail("rename of {s}: subject '{s}'", .{ ch.name, subject });
        const block = try commands.trailersOf(arena, c.message);
        const want = [_]commands.Trailer{.{ .key = "Milestone", .value = name }};
        try expectBlock(report, "rename", block, &want);
    }
    // Every issue that needed it.
    for (b.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, "refs/issues/")) continue;
        const n = b.naive(r.oid) catch continue;
        if (!std.mem.eql(u8, n.milestone_id, id) or std.mem.eql(u8, n.milestone, name)) continue;
        for (changes) |ch| {
            if (std.mem.eql(u8, ch.name, r.name)) break;
        } else try report.fail("milestone rename left {s} with '{s}'", .{ r.name, n.milestone });
    }
}

/// The one issue `id` names, as its ref. Null after reporting otherwise.
fn targetRef(
    b: commands.Clone,
    id: []const u8,
    report: *Report,
    cmd: []const u8,
) Allocator.Error!?[]const u8 {
    const m = try b.matching(id);
    if (m.len != 1) {
        try report.fail("{s} succeeded although '{s}' matches {d} issues", .{ cmd, id, m.len });
        return null;
    }
    return m[0];
}

/// A reaction is one commit with the reaction trailers, or nothing when it
/// is already as asked (format.md §5).
fn checkReact(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.React,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const name = (try targetRef(b, x.id, report, "react")) orelse return;
    const tip = b.ref(name).?;
    var target: []const u8 = "-";
    if (x.on) |prefix| {
        var found: ?[]const u8 = null;
        for (try commentCommits(arena, b, tip)) |hex| {
            if (!std.mem.startsWith(u8, hex, prefix)) continue;
            if (found != null) return report.fail("react succeeded with an ambiguous comment", .{});
            found = hex;
        }
        target = found orelse return report.fail(
            "react succeeded on a comment that isn't there",
            .{},
        );
    }
    const member = try std.fmt.allocPrint(
        arena,
        "{s} {s} {s}",
        .{ target, x.emoji, world.identity.email },
    );
    const has = commands.containsText((try b.naive(tip)).reactions, member);
    if (has != x.undo) {
        // Already as asked: nothing written.
        if (!std.mem.eql(
            u8,
            a.ref(name) orelse "",
            tip,
        )) try report.fail("react wrote a reaction that changes nothing", .{});
        return;
    }
    const c = (try appendCommit(arena, world, b, a, "react", x.id, report)) orelse return;
    var want: std.ArrayList(commands.Trailer) = .empty;
    try want.append(arena, .{ .key = "X-Event", .value = "reaction" });
    if (x.on != null) try want.append(arena, .{ .key = "X-Comment", .value = target });
    try want.append(arena, .{
        .key = "X-Reaction",
        .value = try std.fmt.allocPrint(arena, "{s}{s}", .{ if (x.undo) "-" else "+", x.emoji }),
    });
    try expectBlock(report, "react", try commands.trailersOf(arena, c.message), want.items);
}

/// Oldest first, along first parents.
fn appended(
    arena: Allocator,
    b: commands.Clone,
    a: commands.Clone,
    name: []const u8,
    report: *Report,
    cmd: []const u8,
) Allocator.Error!?[]const object.Commit {
    const changes = try refChanges(arena, b, a);
    if (changes.len != 1 or !std.mem.eql(u8, changes[0].name, name) or changes[0].new == null) {
        try report.fail("{s} must advance exactly {s}", .{ cmd, name });
        return null;
    }
    const old = changes[0].old.?;
    var chain: std.ArrayList(object.Commit) = .empty;
    var hex = changes[0].new.?;
    while (!std.mem.eql(u8, hex, old)) {
        const c = a.commit(hex) orelse {
            try report.fail("{s}: new tip is not a commit chain onto the old one", .{cmd});
            return null;
        };
        if (c.parents.len != 1 or chain.items.len > 2) {
            try report.fail("{s}: wrote something other than a short linear chain", .{cmd});
            return null;
        }
        try chain.insert(arena, 0, c);
        hex = try c.parents[0].hexAlloc(arena);
    }
    return chain.items;
}

fn checkDeleted(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    deleted: bool,
    x: command.Lifecycle,
    report: *Report,
) Allocator.Error!void {
    const cmd = if (deleted) "delete" else "restore";
    const name = (try targetRef(b, x.id, report, cmd)) orelse return;
    const before_tip = b.ref(name).?;
    const naive = b.naive(before_tip) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoRule => return report.skip("delete/restore on a history the oracle can't read"),
    };
    const was = std.mem.eql(u8, naive.deleted, "true");
    if (was == deleted) {
        // Already in that state, nothing to write.
        const changed = (try refChanges(arena, b, a)).len;
        if (changed != 0) try report.fail("{s}: no-op wrote refs", .{cmd});
        return;
    }
    const chain = (try appended(arena, b, a, name, report, cmd)) orelse return;
    if (chain.len != 1) return report.fail("{s}: expected one commit", .{cmd});
    try checkIdentity(world, chain[0], report);
    const block = try commands.trailersOf(arena, chain[0].message);
    try expectBlock(report, cmd, block, &.{.{
        .key = "X-Deleted",
        .value = if (deleted) "true" else "false",
    }});
    try expectSubject(arena, report, cmd, x.message, chain[0].message);
}

/// Non-root, single-parent commits without `X-Event`.
pub fn commentCommits(
    arena: Allocator,
    c: commands.Clone,
    tip: []const u8,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var walk = try c.walk(tip);
    while (try walk.next()) |x| {
        const block = try commands.trailersOf(arena, x.commit.message);
        var event = false;
        for (block.trailers) |t| if (std.ascii.eqlIgnoreCase(t.key, "X-Event")) {
            event = true;
        };
        if (x.commit.parents.len == 1 and !event) try out.append(arena, x.hex);
    }
    return out.items;
}

fn checkCommentEvent(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.CommentEvent,
    report: *Report,
) Allocator.Error!void {
    const kind = switch (x.kind) {
        .edit => "comment-edit",
        .delete => "comment-delete",
        .restore => "comment-restore",
    };
    const name = (try targetRef(b, x.id, report, "comment")) orelse return;
    // Resolves among the issue's comments, 4+ characters.
    var target: ?[]const u8 = null;
    for (try commentCommits(arena, b, b.ref(name).?)) |hex| {
        if (x.target.len >= 4 and std.mem.startsWith(u8, hex, x.target)) {
            if (target != null)
                return report.fail("comment event: '{s}' is ambiguous", .{x.target});
            target = hex;
        }
    }
    const t = target orelse
        return report.fail("comment event succeeded on unknown '{s}'", .{x.target});
    // One that changes nothing isn't written: deleting a deleted comment,
    // restoring a shown one, or an edit to the same text. Which way
    // concurrent events resolve is the library's merge rule, so only a
    // comment never deleted is judged.
    if ((try refChanges(arena, b, a)).len == 0) {
        if (!configEqual(b.clone, a.clone)) try report.fail("comment event changed config", .{});
        if (x.kind == .delete) {
            const naive = b.naive(b.ref(name).?) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NoRule => return report.skip("a comment event that wrote nothing"),
            };
            const ever = for (naive.comment_histories) |h| {
                if (!std.mem.eql(u8, h.comment, t)) continue;
                break for (h.revisions) |r| {
                    if (std.mem.eql(u8, r.kind, "delete")) break true;
                } else false;
            } else false;
            if (!ever) return report.fail(
                "comment delete of {s} wrote nothing, but it was never deleted",
                .{t[0..7]},
            );
        }
        return report.skip("a comment event that wrote nothing");
    }
    const chain = (try appended(arena, b, a, name, report, "comment")) orelse return;
    if (chain.len != 1) return report.fail("comment event: expected one commit", .{});
    try checkIdentity(world, chain[0], report);
    const block = try commands.trailersOf(arena, chain[0].message);
    try expectBlock(report, "comment", block, &.{
        .{ .key = "X-Event", .value = kind },
        .{ .key = "X-Comment", .value = t },
    });
    if (x.kind == .edit) {
        // The new text is the body, exactly.
        const want = try eventBody(arena, x.text orelse "", &.{
            .{ "X-Event", kind },
            .{ "X-Comment", t },
        });
        if (!std.mem.eql(u8, want, afterSubject(chain[0].message))) try report.fail(
            "comment edit wrote\n{s}\nexpected after the subject\n{s}",
            .{ chain[0].message, want },
        );
    }
}

fn checkDescription(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    x: command.Edit,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const name = (try targetRef(b, x.id, report, "edit")) orelse return;
    // The description and every field as they were: the oracle doesn't
    // read the description's text.
    if ((try refChanges(arena, b, a)).len == 0)
        return report.skip("an edit --description that wrote nothing");
    const chain = (try appended(arena, b, a, name, report, "edit")) orelse return;
    // One commit: the other changes ride along on the event.
    if (chain.len != 1) return report.fail("edit --description wrote {d} commits", .{chain.len});
    const desc = chain[0];
    try checkIdentity(world, desc, report);
    var want: std.ArrayList(commands.Trailer) = .empty;
    if (x.changesFields()) {
        const previous = try b.naive(desc.parents[0].hex().slice());
        const resolved = (try commands.resolveExt(arena, b, x.ext, x.milestone, previous)) orelse
            return report.fail("edit succeeded with values the oracle rejects", .{});
        try want.appendSlice(
            arena,
            try commands.expectedEditTrailers(arena, b, x, resolved, previous),
        );
    }
    try want.append(arena, .{ .key = "X-Event", .value = "description-edit" });
    const block = try commands.trailersOf(arena, desc.message);
    try expectBlock(report, "edit", block, want.items);
    var pairs: std.ArrayList([2][]const u8) = .empty;
    for (want.items) |t| try pairs.append(arena, .{ t.key, t.value });
    const text = try std.mem.join(arena, "\n\n", x.description);
    const body = try eventBody(arena, text, pairs.items);
    if (!std.mem.eql(u8, body, afterSubject(desc.message))) try report.fail(
        "description edit wrote\n{s}\nexpected after the subject\n{s}",
        .{ desc.message, body },
    );
}

/// What follows the subject: `<text>\n\nK: v\n...`, with the text trimmed
/// at the end and left out when empty, the way format 1 messages are laid
/// out.
fn eventBody(
    arena: Allocator,
    text: []const u8,
    trailer_list: []const [2][]const u8,
) Allocator.Error![]const u8 {
    var w: std.Io.Writer.Allocating = .init(arena);
    const body = std.mem.trimEnd(u8, text, " \t\r\n");
    if (body.len > 0) w.writer.print("{s}\n\n", .{body}) catch return error.OutOfMemory;
    for (trailer_list) |t| {
        w.writer.print("{s}: {s}\n", .{ t[0], t[1] }) catch return error.OutOfMemory;
    }
    return w.written();
}

pub fn expectBlock(
    report: *Report,
    cmd: []const u8,
    block: commands.Block,
    want: []const commands.Trailer,
) Allocator.Error!void {
    if (block.trailers.len != want.len) {
        try report.fail(
            "{s}: {d} trailers written, expected {d}",
            .{ cmd, block.trailers.len, want.len },
        );
        return;
    }
    for (block.trailers, want) |g, w| {
        // Label order doesn't matter.
        const same_value = if (std.mem.eql(
            u8,
            g.key,
            "Labels",
        ) and std.mem.eql(u8, w.key, "Labels"))
            sameLabelSet(g.value, w.value)
        else
            std.mem.eql(u8, g.value, w.value);
        if (!std.mem.eql(u8, g.key, w.key) or !same_value)
            try report.fail(
                "{s}: trailer '{s}: {s}', expected '{s}: {s}'",
                .{ cmd, g.key, g.value, w.key, w.value },
            );
    }
}

fn sameLabelSet(a: []const u8, b: []const u8) bool {
    var buf: [4096]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const arena = fba.allocator();
    const la = commands.splitLabels(arena, a) catch return false;
    const lb = commands.splitLabels(arena, b) catch return false;
    return commands.sameSet(la, lb);
}

pub fn sameLines(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!std.mem.eql(u8, x, y)) return false;
    return true;
}

pub fn checkIdentity(world: World, c: object.Commit, report: *Report) Allocator.Error!void {
    if (!std.mem.eql(u8, c.author.name, world.identity.name) or !std.mem.eql(
        u8,
        c.author.email,
        world.identity.email,
    ))
        try report.fail("commit author is not the world identity", .{});
}

pub fn isV4Uuid(id: []const u8) bool {
    if (id.len != 36) return false;
    for (id, 0..) |ch, i| {
        const hyphen = i == 8 or i == 13 or i == 18 or i == 23;
        if (hyphen != (ch == '-')) return false;
        if (!hyphen and !hex_fmt.isLowerDigit(ch)) return false;
    }
    return id[14] == '4' and (id[19] == '8' or id[19] == '9' or id[19] == 'a' or id[19] == 'b');
}

fn expectCloneUnchanged(
    arena: Allocator,
    format: object.ObjectFormat,
    b: World.Clone,
    a: World.Clone,
    report: *Report,
    objects_too: bool,
) Allocator.Error!void {
    // A read may refresh the parent cache: its ref and the blob.
    const cache_before = findRef(b, issuez.engine.parent_cache_ref);
    const cache_after = findRef(a, issuez.engine.parent_cache_ref);
    const cache_moved = cache_after != null and
        (cache_before == null or !std.mem.eql(u8, cache_before.?, cache_after.?));
    if (objects_too) {
        const bo = try objectSet(arena, format, b);
        const ao = try objectSet(arena, format, a);
        const cache_blob: u32 = @intFromBool(cache_moved and !bo.contains(cache_after.?));
        if (bo.count() + cache_blob != ao.count())
            try report.fail(
                "clone '{s}': objects changed ({d} -> {d})",
                .{ a.name, bo.count(), ao.count() },
            );
    }
    var b_refs: usize = 0;
    var a_refs: usize = 0;
    for (b.refs) |r| b_refs += @intFromBool(!std.mem.startsWith(u8, r.name, cache_prefix));
    for (a.refs) |r| a_refs += @intFromBool(!std.mem.startsWith(u8, r.name, cache_prefix));
    if (b_refs != a_refs) {
        try report.fail("clone '{s}': refs changed", .{a.name});
    } else for (b.refs) |r| {
        if (std.mem.startsWith(u8, r.name, cache_prefix)) continue;
        const now = findRef(a, r.name);
        if (now == null or !std.mem.eql(u8, now.?, r.oid))
            try report.fail("clone '{s}': ref {s} changed", .{ a.name, r.name });
    }
    if (!configEqual(b, a)) try report.fail("clone '{s}': config changed", .{a.name});
}

const testing = std.testing;

test isOwnedRef {
    try testing.expect(isOwnedRef("refs/issues/abc"));
    try testing.expect(isOwnedRef("refs/remotes/origin/issues/abc"));
    try testing.expect(isOwnedRef("refs/issuez-sync/origin/merged/issues/abc"));
    try testing.expect(!isOwnedRef("refs/heads/main"));
    try testing.expect(!isOwnedRef("refs/remotes/origin/main"));
}

test "foreign refs and lost objects" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const msg = "tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904\n" ++
        "author T <t@e.x> 1 +0000\ncommitter T <t@e.x> 1 +0000\n\nx\n";
    const oid = object.hashObject(.sha1, .commit, msg).hex();
    const obj: World.StoredObject = .{ .kind = .commit, .data = msg };

    const before: World = .{ .clones = &.{.{
        .name = "a",
        .objects = &.{obj},
        .refs = &.{.{ .name = "refs/heads/main", .oid = oid.slice() }},
    }} };
    const after: World = .{ .clones = &.{.{ .name = "a" }} };

    var report: Report = .{ .arena = arena };
    try checkTransition(arena, before, after, null, .{ .read = &.{"version"} }, 0, &report);
    try testing.expect(!report.ok());
    try testing.expect(report.violations.items.len >= 2);

    var report2: Report = .{ .arena = arena };
    try checkTransition(arena, before, before, null, .{ .read = &.{"version"} }, 0, &report2);
    try testing.expect(report2.ok());

    // Unknown commands fail in the CLI and change nothing.
    var report3: Report = .{ .arena = arena };
    try checkTransition(arena, before, after, null, .{ .read = &.{"frobnicate"} }, 1, &report3);
    try testing.expect(!report3.ok());
}

test {
    _ = command;
    _ = patch;
    _ = upstream;
}

/// Magic bytes, no animation.
fn sniffMedia(data: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, data, "\x89PNG\r\n\x1a\n")) {
        const idat = std.mem.find(u8, data, "IDAT") orelse data.len;
        const iend = std.mem.find(u8, data, "IEND") orelse data.len;
        const actl = std.mem.find(u8, data, "acTL") orelse return "image/png";
        return if (actl < @min(idat, iend)) null else "image/png";
    }
    if (data.len >= 3 and data[0] == 0xff and data[1] == 0xd8 and data[2] == 0xff)
        return "image/jpeg";
    if (data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and
        std.mem.eql(u8, data[8..12], "WEBP"))
    {
        if (std.mem.find(u8, data, "ANIM") != null or std.mem.find(u8, data, "ANMF") != null)
            return null;
        if (std.mem.find(u8, data, "VP8X")) |p| {
            if (p + 8 < data.len and data[p + 8] & 0x02 != 0) return null;
        }
        return "image/webp";
    }
    return null;
}

/// Basename, control characters as spaces, trimmed, "attachment" if empty.
/// Fuzz names are ASCII.
fn displayName(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var base = raw;
    if (std.mem.findLastAny(u8, base, "/\\")) |i| base = base[i + 1 ..];
    const out = try arena.dupe(u8, base);
    for (out) |*ch| if (ch.* < 0x20 or ch.* == 0x7f) {
        ch.* = ' ';
    };
    const t = std.mem.trim(u8, out, " ");
    return if (t.len == 0) "attachment" else t[0..@min(t.len, attachment_fmt.max_name_bytes)];
}

fn worldFile(world: World, path: []const u8) ?[]const u8 {
    for (world.files) |f| if (std.mem.eql(u8, f.path, path)) return f.data;
    return null;
}

pub fn sha256Hex(data: []const u8) [64]u8 {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// GitSim's `sim.lfs`, last value wins.
fn hasGitLfs(clone: World.Clone) bool {
    var on = true;
    for (clone.config) |e| if (std.mem.eql(u8, e.key, "sim.lfs")) {
        on = !std.mem.eql(u8, e.value, "false");
    };
    return on;
}

fn lfsHas(clone: World.Clone, store: anytype, sha: []const u8) bool {
    for (clone.lfs) |o| if (o.store == store and std.mem.eql(u8, o.sha256, sha)) return true;
    return false;
}

/// One commit on the issue with exactly the expected trailers, the bytes in
/// our LFS store, and for add and rm the derived ref moved to a tree with
/// one pointer per present attachment.
fn checkAttach(
    arena: Allocator,
    world: World,
    b: commands.Clone,
    a: commands.Clone,
    parsed: command.Attach,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const cmd = "attach";
    const name = (try targetRef(b, parsed.id, report, cmd)) orelse return;
    const id = name["refs/issues/".len..];
    const derived = try std.fmt.allocPrint(arena, "refs/attachments/{s}", .{id});
    const before = b.naive(b.ref(name).?) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoRule => return report.skip("attach on a history the oracle can't read"),
    };

    const changes = try refChanges(arena, b, a);
    var issue_moved = false;
    var derived_moved = false;
    for (changes) |ch| {
        if (std.mem.eql(u8, ch.name, name)) {
            issue_moved = true;
        } else if (std.mem.eql(u8, ch.name, derived)) {
            derived_moved = true;
        } else try report.fail("{s} changed {s}", .{ cmd, ch.name });
    }
    if (!issue_moved) return report.fail("{s} didn't write the issue", .{cmd});
    const chain = (try appendedOne(b, a, name, report, cmd)) orelse return;
    try checkIdentity(world, chain, report);
    const block = try commands.trailersOf(arena, chain.message);

    var want: std.ArrayList(commands.Trailer) = .empty;
    const is_add = parsed.sub == .add or parsed.sub == .comment;
    if (parsed.sub == .comment and parsed.text == null)
        return report.fail("comment --attach without -m succeeded", .{});
    if (is_add) {
        const files = parsed.words;
        if (files.len == 0) return report.fail("{s} succeeded without files", .{cmd});
        if (parsed.name != null and files.len != 1)
            return report.fail("--name with several files", .{});
        if (before.attachments.len + files.len > attachment_fmt.max_per_issue)
            return report.fail(
                "{s} exceeded {d} attachments",
                .{ cmd, attachment_fmt.max_per_issue },
            );
        if (block.trailers.len != files.len) return report.fail(
            "{s}: {d} trailers for {d} files",
            .{ cmd, block.trailers.len, files.len },
        );
        var seen: std.ArrayList([]const u8) = .empty;
        for (files, block.trailers) |path, t| {
            const data = worldFile(world, path) orelse
                return report.fail("{s} succeeded on missing file '{s}'", .{ cmd, path });
            if (data.len == 0 or data.len > attachment_fmt.max_bytes)
                return report.fail("{s} accepted a file of {d} bytes", .{ cmd, data.len });
            const media = sniffMedia(data) orelse
                return report.fail("{s} accepted '{s}' (not a still image)", .{ cmd, path });
            const got = commands.parseAttachment(t.value) orelse
                return report.fail("{s}: malformed trailer '{s}'", .{ cmd, t.value });
            if (!std.mem.eql(u8, t.key, "X-Attachment"))
                try report.fail("{s}: key {s}", .{ cmd, t.key });
            if (!isV4Uuid(got.id)) try report.fail("{s}: non-v4 attachment id", .{cmd});
            for (before.attachments) |p| if (std.mem.eql(u8, p.id, got.id))
                try report.fail("{s}: reused attachment id", .{cmd});
            for (seen.items) |s| {
                if (std.mem.eql(u8, s, got.id)) try report.fail("{s}: duplicate id", .{cmd});
            }
            try seen.append(arena, got.id);
            const sha = sha256Hex(data);
            const exp: commands.NaiveAttachment = .{
                .id = got.id,
                .media = media,
                .size = try std.fmt.allocPrint(arena, "{d}", .{data.len}),
                .sha256 = &sha,
                .name = try displayName(arena, parsed.name orelse path),
            };
            try want.append(arena, .{ .key = "X-Attachment", .value = try exp.value(arena) });
            if (!lfsHas(a.clone, .issuez, &sha))
                try report.fail("{s}: bytes of '{s}' not in the LFS store", .{ cmd, path });
        }
    } else {
        const rm = parsed.sub == .rm;
        const prefixes = if (rm) parsed.words else parsed.words[0..@min(1, parsed.words.len)];
        if (prefixes.len == 0 or (!rm and parsed.words.len != 2))
            return report.fail("{s} {t}: wrong arguments succeeded", .{ cmd, parsed.sub });
        for (prefixes) |p| {
            if (p.len < 4) return report.fail("{s}: short attachment id accepted", .{cmd});
            var hit: ?commands.NaiveAttachment = null;
            var n: usize = 0;
            for (before.attachments) |x| if (std.mem.startsWith(u8, x.id, p)) {
                hit = x;
                n += 1;
            };
            if (n != 1) return report.fail("{s}: '{s}' matched {d} attachments", .{ cmd, p, n });
            if (rm) {
                try want.append(arena, .{ .key = "X-Attachment-Removed", .value = hit.?.id });
            } else {
                var renamed = hit.?;
                renamed.name = try displayName(arena, parsed.words[1]);
                const v = try renamed.value(arena);
                try want.append(arena, .{ .key = "X-Attachment", .value = v });
            }
        }
        if (!rm and derived_moved) try report.fail("rename moved the derived ref", .{});
    }
    try expectBlock(report, cmd, block, want.items);
    try expectSubject(arena, report, cmd, parsed.text, chain.message);
    if (is_add or parsed.sub == .rm) {
        if (!derived_moved) return report.fail("{s} didn't move {s}", .{ cmd, derived });
        try checkDerived(arena, b, a, id, report);
    }
}

/// One commit on top of the old value, fixed identity, the issue tip
/// recorded, one LFS pointer per present attachment.
fn checkDerived(
    arena: Allocator,
    b: commands.Clone,
    a: commands.Clone,
    id: []const u8,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const derived = try std.fmt.allocPrint(arena, "refs/attachments/{s}", .{id});
    const issue_ref = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{id});
    const tip = a.ref(derived) orelse return report.fail("{s} missing", .{derived});
    const c = a.commit(tip) orelse return report.fail("{s}: not a commit", .{derived});
    const old = b.ref(derived);
    if (old) |o| {
        if (c.parents.len != 1 or !std.mem.eql(u8, c.parents[0].hex().slice(), o))
            try report.fail("{s}: not one commit on its old tip", .{derived});
    } else if (c.parents.len != 0) try report.fail("{s}: new ref with parents", .{derived});
    if (!std.mem.eql(u8, c.author.email, "git-issue@invalid") or
        !std.mem.eql(u8, c.committer.email, "git-issue@invalid"))
        try report.fail("{s}: identity {s}", .{ derived, c.author.email });
    const issue_tip = a.ref(issue_ref).?;
    const want_trailers = try std.fmt.allocPrint(
        arena,
        "X-Issue: {s}\nX-Issue-Tip: {s}\n",
        .{ id, issue_tip },
    );
    if (!std.mem.eql(u8, afterSubject(c.message), want_trailers))
        try report.fail("{s}: message\n{s}", .{ derived, c.message });
    const naive = a.naive(issue_tip) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoRule => return report.skip("derived ref of a history the oracle can't read"),
    };
    const tree_hex = try c.tree.hexAlloc(arena);
    const entries: []const object.Tree.Entry = if (c.tree.eql(object.emptyTree(a.format)))
        &.{}
    else blk: {
        const o = a.objects.get(tree_hex) orelse
            return report.fail("{s}: missing tree", .{derived});
        break :blk object.Tree.parse(arena, a.format, o.data) catch
            return report.fail("{s}: bad tree", .{derived});
    };
    if (entries.len != naive.attachments.len)
        return report.fail(
            "{s}: {d} entries for {d} attachments",
            .{ derived, entries.len, naive.attachments.len },
        );
    for (naive.attachments) |att| {
        const fname = try std.fmt.allocPrint(arena, "{s}.{s}", .{ att.id, att.extension() });
        const e = for (entries) |e| {
            if (std.mem.eql(u8, e.name, fname)) break e;
        } else {
            try report.fail("{s}: no entry {s}", .{ derived, fname });
            continue;
        };
        const blob = a.objects.get(try e.oid.hexAlloc(arena)) orelse {
            try report.fail("{s}: missing pointer blob", .{derived});
            continue;
        };
        const pointer = try std.fmt.allocPrint(
            arena,
            "version https://git-lfs.github.com/spec/v1\noid sha256:{s}\nsize {s}\n",
            .{ att.sha256, att.size },
        );
        if (blob.kind != .blob or !std.mem.eql(u8, blob.data, pointer))
            try report.fail("{s}: wrong pointer for {s}", .{ derived, fname });
    }
}

/// `fsck --repair` only touches derived refs, and gets them right.
fn checkRepair(
    arena: Allocator,
    b: commands.Clone,
    a: commands.Clone,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    for (try refChanges(arena, b, a)) |ch| {
        if (!std.mem.startsWith(u8, ch.name, "refs/attachments/")) {
            try report.fail("fsck --repair changed {s}", .{ch.name});
            continue;
        }
        const id = ch.name["refs/attachments/".len..];
        if (a.ref(try std.fmt.allocPrint(arena, "refs/issues/{s}", .{id})) == null) {
            try report.fail("fsck --repair wrote {s} for no issue", .{ch.name});
            continue;
        }
        try checkDerived(arena, b, a, id, report);
    }
}

/// After merge, push or sync every derived ref matches its issue and none
/// was rewound.
fn checkDerivedAfterSync(
    arena: Allocator,
    before: World,
    after: World,
    target: usize,
    report: *Report,
) (Allocator.Error || error{NoRule})!void {
    const b = try commands.Clone.init(arena, before.format, before.clones[target]);
    const a = try commands.Clone.init(arena, after.format, after.clones[target]);
    for (a.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, "refs/issues/")) continue;
        const id = r.name["refs/issues/".len..];
        const naive = a.naive(r.oid) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoRule => {
                try report.skip("derived ref after sync of a history the oracle can't read");
                continue;
            },
        };
        const derived = try std.fmt.allocPrint(arena, "refs/attachments/{s}", .{id});
        const tip = a.ref(derived) orelse {
            if (naive.attachments.len > 0)
                try report.fail("sync left {s} without {s}", .{ id, derived });
            continue;
        };
        // A purge rebuilds it without its history.
        if (b.ref(derived)) |old| if (!try isAncestorIn(a, old, tip) and
            try purge.of(a, id) == null)
            try report.fail("sync rewound {s}", .{derived});
        // Hashed from our own reading of the issue.
        var entries: std.ArrayList(object.Tree.Entry) = .empty;
        for (naive.attachments) |att| {
            const pointer = try std.fmt.allocPrint(
                arena,
                "version https://git-lfs.github.com/spec/v1\noid sha256:{s}\nsize {s}\n",
                .{ att.sha256, att.size },
            );
            try entries.append(arena, .{
                .name = try std.fmt.allocPrint(arena, "{s}.{s}", .{ att.id, att.extension() }),
                .oid = object.hashObject(a.format, .blob, pointer),
            });
        }
        const tree_data = try object.Tree.serializeAlloc(arena, entries.items);
        const want = object.hashObject(a.format, .tree, tree_data);
        const c = a.commit(tip) orelse {
            try report.fail("{s} is not a commit", .{derived});
            continue;
        };
        if (!c.tree.eql(want)) try report.fail("sync left {s} out of date", .{derived});
    }
}

fn appendedOne(
    b: commands.Clone,
    a: commands.Clone,
    name: []const u8,
    report: *Report,
    cmd: []const u8,
) Allocator.Error!?object.Commit {
    const old = b.ref(name).?;
    const new = a.ref(name) orelse {
        try report.fail("{s} deleted {s}", .{ cmd, name });
        return null;
    };
    const c = a.commit(new) orelse {
        try report.fail("{s}: {s} is not a commit", .{ cmd, name });
        return null;
    };
    if (c.parents.len != 1 or !std.mem.eql(u8, c.parents[0].hex().slice(), old)) {
        try report.fail("{s}: expected one commit on {s}", .{ cmd, name });
        return null;
    }
    return c;
}
