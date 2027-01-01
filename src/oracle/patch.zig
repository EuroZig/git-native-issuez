//! Oracle rules for patches (format.md §12): what `patch <sub>` writes,
//! what a sync writes to patches whose branches moved, and what a merge
//! may do to the code. Commits, trees and branches are read from the
//! objects; nothing here asks the engine.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const object = issuez.backend.object;
const World = issuez.backend.GitSim.World;
const commands = @import("commands.zig");
const command = @import("command.zig");
const root = @import("root.zig");

const Clone = commands.Clone;
const NaiveIssue = commands.NaiveIssue;
const Trailer = commands.Trailer;
const Report = root.Report;
const Error = commands.RuleError;
const eql = std.mem.eql;

const issue_prefix = "refs/issues/";
const heads_prefix = "refs/heads/";
/// The worlds' remote.
const remote = "origin";

/// One `patch` command that wrote to clone `b`, which is `a` now.
pub const Call = struct {
    arena: Allocator,
    world: World,
    b: Clone,
    a: Clone,
    x: command.Patch,
    report: *Report,

    fn cmd(k: Call) []const u8 {
        return (command.Command{ .patch = k.x }).verb();
    }

    fn fail(k: Call, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try k.report.fail("{s}: " ++ fmt, .{k.cmd()} ++ args);
    }

    /// What is given for the commit to say: blank is nothing.
    fn message(k: Call) ?[]const u8 {
        const text = k.x.text orelse return null;
        return if (std.mem.trim(u8, text, " \t\r\n").len == 0) null else text;
    }

    /// The one issue `prefix` names, by ID.
    fn issue(k: Call, prefix: []const u8) Allocator.Error!?[]const u8 {
        const found = try k.b.matching(prefix);
        if (found.len == 1) return found[0][issue_prefix.len..];
        try k.fail("succeeded although '{s}' matches {d} issues", .{ prefix, found.len });
        return null;
    }

    /// The refs that changed are `want`, and `free` if given.
    fn expectRefs(k: Call, want: []const root.RefChange, free: ?[]const u8) Allocator.Error!void {
        if (!root.configEqual(k.b.clone, k.a.clone)) try k.fail("changed config", .{});
        const changes = try root.refChanges(k.arena, k.b, k.a);
        for (changes) |ch| {
            if (free != null and eql(u8, ch.name, free.?)) continue;
            for (want) |w| {
                if (!eql(u8, w.name, ch.name)) continue;
                if (!sameText(w.new, ch.new)) try k.fail(
                    "{s} is {s}, expected {s}",
                    .{ ch.name, ch.new orelse "gone", w.new orelse "gone" },
                );
                break;
            } else try k.fail("changed {s}", .{ch.name});
        }
        for (want) |w| if (!sameText(k.a.ref(w.name), w.new))
            try k.fail("left {s} as it was", .{w.name});
    }

    const Target = struct { id: []const u8, name: []const u8, tip: []const u8, n: NaiveIssue };

    fn target(k: Call) Error!?Target {
        const id = (try k.issue(k.x.id)) orelse return null;
        const name = try std.mem.concat(k.arena, u8, &.{ issue_prefix, id });
        const tip = k.b.ref(name).?;
        const n = try k.b.naive(tip);
        if (n.isPatch()) return .{ .id = id, .name = name, .tip = tip, .n = n };
        try k.fail("succeeded on {s}, which is no patch", .{id});
        return null;
    }

    /// The one commit written on `t`, or none; and `also`.
    fn commitOn(k: Call, t: Target, also: []const root.RefChange) Error!?object.Commit {
        try k.expectRefs(also, t.name);
        const c = k.a.commit(k.a.ref(t.name) orelse "") orelse {
            try k.fail("{s} is no commit now", .{t.name});
            return null;
        };
        if (c.parents.len != 1 or !eql(u8, c.parents[0].hex().slice(), t.tip)) {
            try k.fail("wrote something other than one commit on {s}", .{t.name});
            return null;
        }
        try k.checkOwn(c);
        return c;
    }

    fn checkOwn(k: Call, c: object.Commit) Allocator.Error!void {
        if (!c.tree.eql(object.emptyTree(k.world.format))) try k.fail("non-empty tree", .{});
        try root.checkIdentity(k.world, c, k.report);
    }

    fn block(k: Call, c: object.Commit, want: []const Trailer) Allocator.Error!void {
        const got = try commands.trailersOf(k.arena, c.message);
        // The sets of a patch: their order is the writer's.
        const ordered = try k.arena.dupe(Trailer, want);
        for (ordered, 0..) |*w, i| {
            const is_set = eql(u8, w.key, "X-Closes") or eql(u8, w.key, "X-Reviewers");
            if (!is_set or i >= got.trailers.len) continue;
            const g = got.trailers[i];
            const same = root.sameMembers(
                try root.splitSet(k.arena, g.value),
                try root.splitSet(k.arena, w.value),
            );
            if (eql(u8, g.key, w.key) and same) w.value = g.value;
        }
        try root.expectBlock(k.report, k.cmd(), got, ordered);
    }
};

fn sameText(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return eql(u8, a.?, b.?);
}

pub fn check(k: Call) Error!void {
    return switch (k.x.sub) {
        .create => checkCreate(k),
        .update => checkUpdate(k),
        .comment => checkComment(k),
        .resolve, .unresolve => checkResolve(k),
        .review => checkReview(k),
        .drafts => checkDrafts(k),
        .reviewers => checkReviewers(k),
        .ready, .draft => checkDraft(k),
        .close, .reopen => {
            _ = (try k.target()) orelse return;
            return root.checkState(k.arena, k.world, k.b, k.a, .{
                .id = k.x.id,
                .state = if (k.x.sub == .close) "closed" else "open",
                .message = k.message(),
            }, k.report);
        },
        .merge => unreachable, // root.checkPatchMerge
    };
}

// ─── The code ──────────────────────────────────────────────────────────

/// A branch's name as `X-Base` and `X-Head` may give it, without
/// `refs/heads/`. Null for another kind of ref.
fn branchName(name: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, name, heads_prefix)) return name[heads_prefix.len..];
    return if (name.len == 0 or std.mem.startsWith(u8, name, "refs/")) null else name;
}

pub fn branch(c: Clone, name: []const u8) Allocator.Error!?[]const u8 {
    const short = branchName(name) orelse return c.ref(name);
    return c.ref(try std.mem.concat(c.arena, u8, &.{ heads_prefix, short }));
}

/// What `name` is on the remote, as last fetched by git or a sync, else
/// here. The sync's counts when it is ahead of git's.
fn baseTip(c: Clone, name: []const u8) Allocator.Error!?[]const u8 {
    const short = branchName(name) orelse return branch(c, name);
    const synced = c.ref(
        try std.mem.concat(c.arena, u8, &.{ sync_prefix, "seen/heads/", short }),
    );
    const fetched = c.ref(try std.mem.concat(c.arena, u8, &.{ tracking_prefix, short })) orelse
        return synced orelse branch(c, name);
    const ahead = if (synced) |x| try root.isAncestorIn(c, fetched, x) else false;
    return if (ahead) synced else fetched;
}

const sync_prefix = "refs/issuez-sync/" ++ remote ++ "/";
const tracking_prefix = "refs/remotes/" ++ remote ++ "/";

/// The commit `head` names, and the branch it is, if one.
fn proposed(c: Clone, head: ?[]const u8) Allocator.Error!?struct { []const u8, ?[]const u8 } {
    const name = head orelse
        return .{ c.ref(c.clone.head) orelse return null, branchName(c.clone.head) };
    if (try branch(c, name)) |tip| return .{ tip, branchName(name) };
    const theirs = try std.mem.concat(c.arena, u8, &.{ tracking_prefix, name });
    if (c.ref(theirs)) |tip| return .{ tip, name };
    return if (c.commit(name) != null) .{ name, null } else null;
}

/// The commits both have that no other such commit descends from.
fn mergeBases(c: Clone, a: []const u8, b: []const u8) Allocator.Error![]const []const u8 {
    const of_a = try c.reach(a);
    const of_b = try c.reach(b);
    var common: std.ArrayList([]const u8) = .empty;
    var it = of_a.keyIterator();
    while (it.next()) |hex| if (of_b.contains(hex.*)) try common.append(c.arena, hex.*);
    var out: std.ArrayList([]const u8) = .empty;
    outer: for (common.items) |x| {
        for (common.items) |y| if (!eql(u8, x, y) and try root.isAncestorIn(c, x, y))
            continue :outer;
        try out.append(c.arena, x);
    }
    return out.items;
}

/// Path to `<mode> <blob>`, of every file in a commit's tree.
const Files = std.array_hash_map.String([]const u8);

fn filesOf(c: Clone, commit_hex: []const u8) Error!Files {
    var out: Files = .empty;
    const cm = c.commit(commit_hex) orelse return error.NoRule;
    try addFiles(c, &out, "", try cm.tree.hexAlloc(c.arena));
    return out;
}

fn addFiles(c: Clone, out: *Files, dir: []const u8, tree: []const u8) Error!void {
    const o = c.objects.get(tree) orelse {
        if (eql(u8, tree, object.emptyTree(c.format).hex().slice())) return;
        return error.NoRule;
    };
    const entries = object.Tree.parse(c.arena, c.format, o.data) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidTree => return error.NoRule,
    };
    for (entries) |e| {
        const path = try std.mem.concat(c.arena, u8, &.{ dir, e.name });
        const hex = try e.oid.hexAlloc(c.arena);
        if (e.isDir()) {
            try addFiles(c, out, try std.mem.concat(c.arena, u8, &.{ path, "/" }), hex);
        } else try out.put(
            c.arena,
            path,
            try std.fmt.allocPrint(c.arena, "{o} {s}", .{ e.mode, hex }),
        );
    }
}

fn sameFiles(a: Files, b: Files) bool {
    if (a.count() != b.count()) return false;
    for (a.keys(), a.values()) |path, v| if (!sameText(v, b.get(path))) return false;
    return true;
}

/// What a file is when two sides changed it: the side that did, or both
/// the same. Null when they disagree: the simulator merges whole files.
fn mergeFiles(arena: Allocator, was: Files, ours: Files, theirs: Files) Allocator.Error!?Files {
    var out: Files = .empty;
    for ([_]Files{ was, ours, theirs }) |all| for (all.keys()) |path| {
        const o = ours.get(path);
        const t = theirs.get(path);
        const w = was.get(path);
        const is = if (sameText(o, w))
            t
        else if (sameText(t, w) or sameText(o, t)) o else return null;
        if (is) |v| try out.put(arena, path, v);
    };
    return out;
}

/// The commits of `head` that `base` doesn't have, parents first.
fn commitsSince(c: Clone, base: []const u8, head: []const u8) Error![]const []const u8 {
    const has = try c.reach(base);
    var out: std.ArrayList([]const u8) = .empty;
    var walk = try c.walk(head);
    while (try walk.next()) |x| if (!has.contains(x.hex)) try out.append(c.arena, x.hex);
    var sorted: std.ArrayList([]const u8) = .empty;
    while (sorted.items.len < out.items.len) for (out.items) |hex| {
        if (commands.containsText(sorted.items, hex)) continue;
        for (c.commit(hex).?.parents) |p| {
            const parent = p.hex();
            if (commands.containsText(out.items, parent.slice()) and
                !commands.containsText(sorted.items, parent.slice())) break;
        } else try sorted.append(c.arena, hex);
    };
    return sorted.items;
}

/// By first parents, the first commit of the branch at `tip` that has
/// `head`: `head` itself when it is one of them.
fn firstWith(c: Clone, head: []const u8, tip: []const u8) Error![]const u8 {
    var at = tip;
    while (true) {
        const cm = c.commit(at) orelse return error.NoRule;
        if (cm.parents.len == 0) return at;
        const before = try cm.parents[0].hexAlloc(c.arena);
        if (!try root.isAncestorIn(c, head, before)) return at;
        at = before;
    }
}

// ─── What a patch is ───────────────────────────────────────────────────

/// The revision `X-Revision` resolves to, when it is one.
fn currentOf(n: NaiveIssue) ?[]const u8 {
    return if (baseOf(n, n.patch[4]) != null) n.patch[4] else null;
}

/// The recorded base of revision `head`, "-" for none. Null: no revision.
fn baseOf(n: NaiveIssue, head: []const u8) ?[]const u8 {
    for (n.revisions) |r| {
        const sp = std.mem.findScalar(u8, r, ' ').?;
        if (eql(u8, r[0..sp], head)) return r[sp + 1 ..];
    }
    return null;
}

const isDone = commands.isDone;

fn isActive(c: Clone, n: NaiveIssue) bool {
    return !isDone(c, n.state) and !eql(u8, n.deleted, "true");
}

fn naiveOf(c: Clone, id: []const u8) Error!?NaiveIssue {
    const tip = c.ref(try std.mem.concat(c.arena, u8, &.{ issue_prefix, id })) orelse return null;
    return try c.naive(tip);
}

/// The valid ones of `X-Closes`.
fn closesOf(arena: Allocator, n: NaiveIssue) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (n.closes) |id| if (commands.isUuidShape(id)) try out.append(arena, id);
    return out.items;
}

// ─── The subcommands ───────────────────────────────────────────────────

fn checkCreate(k: Call) Error!void {
    const arena = k.arena;
    const x = k.x;
    const base = x.base orelse blk: {
        // The branch the remote has checked out: the hub's is main.
        for ([_][]const u8{ "main", "master" }) |name|
            if (try baseTip(k.b, name) != null) break :blk name;
        return k.fail("succeeded without a base branch", .{});
    };
    const tip = (try baseTip(k.b, base)) orelse
        return k.fail("succeeded without the base branch '{s}'", .{base});
    const head, const on = (try proposed(k.b, x.head)) orelse
        return k.fail("succeeded without the commit", .{});
    // Following the base would follow everyone.
    const name: ?[]const u8 = if (on != null and eql(u8, on.?, branchName(base) orelse base))
        null
    else
        on;
    const since = try commitsSince(k.b, tip, head);
    if (since.len == 0) return k.fail("proposed nothing", .{});
    if (name) |h| for (k.b.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, issue_prefix)) continue;
        const n = try k.b.naive(r.oid);
        if (n.isPatch() and isActive(k.b, n) and eql(u8, n.patch[1], base) and
            eql(u8, branchName(n.patch[2]) orelse "", h))
            try k.fail("made a second patch of '{s}'; {s} is one", .{ h, r.name });
    };
    var closes: std.ArrayList([]const u8) = .empty;
    for (x.closes) |prefix| {
        const id = (try k.issue(prefix)) orelse return;
        if ((try naiveOf(k.b, id)).?.isPatch()) try k.fail("closes a patch", .{});
        if (!commands.containsText(closes.items, id)) try closes.append(arena, id);
    }

    const made = for (try root.refChanges(arena, k.b, k.a)) |ch| {
        if (std.mem.startsWith(u8, ch.name, issue_prefix)) break ch;
    } else return k.fail("made no patch", .{});
    const id = made.name[issue_prefix.len..];
    if (made.old != null or !root.isV4Uuid(id)) try k.fail("wrote {s}", .{made.name});
    try k.expectRefs(&.{try pinOf(arena, id, head)}, made.name);
    const c = k.a.commit(made.new orelse "") orelse return k.fail("wrote no commit", .{});
    if (c.parents.len != 0) try k.fail("the root has parents", .{});
    try k.checkOwn(c);

    const bases = try mergeBases(k.b, tip, head);
    const got = try commands.trailersOf(arena, c.message);
    const from = issuez.format.trailers.lastValue(got, "X-Revision-Base") orelse "";
    if (!commands.containsText(bases, from)) try k.fail("{s} is no merge base", .{from});

    var want: std.ArrayList(Trailer) = .empty;
    try want.append(arena, .{ .key = "State", .value = "open" });
    try want.append(arena, .{ .key = "X-Kind", .value = "patch" });
    try want.append(arena, .{ .key = "X-Base", .value = base });
    if (name) |h| try want.append(arena, .{ .key = "X-Head", .value = h });
    if (x.as_draft) try want.append(arena, .{ .key = "X-Draft", .value = "true" });
    try want.append(arena, .{ .key = "X-Revision", .value = head });
    try want.append(arena, .{ .key = "X-Revision-Base", .value = from });
    if (closes.items.len > 0) try want.append(arena, .{
        .key = "X-Closes",
        .value = try std.mem.join(arena, ", ", closes.items),
    });
    const people = try commands.assigneeSet(arena, x.reviewers, &.{});
    if (people.len > 0) try want.append(arena, .{
        .key = "X-Reviewers",
        .value = try std.mem.join(arena, ", ", people),
    });
    try want.append(arena, .{ .key = "Format-Version", .value = "1" });
    try k.block(c, want.items);

    // The title and the text: given, or what the one commit says.
    const says: ?[]const u8 = if (since.len == 1) k.b.commit(since[0]).?.message else null;
    const title = x.title orelse try commands.subjectOf(arena, says orelse
        return k.fail("made up a title for {d} commits", .{since.len}));
    try root.expectSubject(arena, k.report, k.cmd(), title, c.message);
    // The commit's text only with its title.
    const body = x.text orelse if (x.title == null) root.afterSubject(says.?) else "";
    const lines = try commands.textLines(arena, c.message);
    const wanted = try commands.contentLines(
        arena,
        try std.mem.join(arena, "\n", &.{ title, body }),
    );
    if (!root.sameLines(lines, wanted)) try k.fail("the text differs:\n{s}", .{c.message});
}

fn pinOf(arena: Allocator, id: []const u8, head: []const u8) Allocator.Error!root.RefChange {
    const name = try std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ root.pin_prefix, id, head });
    return .{ .name = name, .old = null, .new = head };
}

fn checkUpdate(k: Call) Error!void {
    const arena = k.arena;
    const x = k.x;
    const t = (try k.target()) orelse return;
    const base = x.base orelse t.n.patch[1];
    const tip = (try baseTip(k.b, base)) orelse
        return k.fail("succeeded without the base branch '{s}'", .{base});
    const now = currentOf(t.n) orelse
        return k.report.skip("an update of a patch whose current revision isn't named");
    const own = t.n.patch[2];
    const head = if (x.head) |h|
        ((try proposed(k.b, h)) orelse return k.fail("succeeded without the commit", .{}))[0]
    else blk: {
        if (issuez.format.fields.isRefName(own)) {
            if (try branch(k.b, own)) |here| break :blk here;
            if (try baseTip(k.b, own)) |there| break :blk there;
        }
        // Without its branch the rest can still change.
        if (x.base == null and x.closes.len == 0 and x.no_closes.len == 0)
            return k.fail("succeeded without the branch", .{});
        break :blk now;
    };
    if (try root.isAncestorIn(k.b, head, tip)) try k.fail("recorded what the base has", .{});

    var want: std.ArrayList(Trailer) = .empty;
    if (x.base) |v| try want.append(arena, .{ .key = "X-Base", .value = v });
    const bases = try mergeBases(k.b, tip, head);
    const wrote = !eql(u8, k.a.ref(t.name) orelse "", t.tip);
    const got = try commands.trailersOf(arena, k.a.commit(k.a.ref(t.name).?).?.message);
    // Of several merge bases any will do.
    const recorded = issuez.format.trailers.lastValue(got, "X-Revision-Base") orelse "";
    const from = if (wrote and commands.containsText(bases, recorded))
        recorded
    else if (bases.len > 0) bases[0] else return k.fail("no commit in common", .{});
    const same = eql(u8, head, now) and commands.containsText(bases, baseOf(t.n, now).?);
    if (!same) {
        try want.append(arena, .{ .key = "X-Revision", .value = head });
        try want.append(arena, .{ .key = "X-Revision-Base", .value = from });
    }
    if (x.closes.len > 0 or x.no_closes.len > 0) {
        const drops = try arena.alloc([]const u8, x.no_closes.len);
        const had = try closesOf(arena, t.n);
        // One of those it closes, which needn't be here, before any other.
        for (x.no_closes, drops) |prefix, *d| {
            var named: ?[]const u8 = null;
            var n: usize = 0;
            for (had) |id| if (std.ascii.startsWithIgnoreCase(id, prefix)) {
                named = id;
                n += 1;
            };
            d.* = if (n == 1) named.? else (try k.issue(prefix)) orelse return;
        }
        var next: std.ArrayList([]const u8) = .empty;
        const adds = try arena.alloc([]const u8, x.closes.len);
        for (x.closes, adds) |prefix, *d| {
            d.* = (try k.issue(prefix)) orelse return;
            const drop = commands.containsText(drops, d.*) or commands.containsText(had, d.*);
            if (!drop and (try naiveOf(k.b, d.*)).?.isPatch()) try k.fail("closes a patch", .{});
        }
        for ([_][]const []const u8{ had, adds }) |ids| for (ids) |id| {
            if (commands.containsText(next.items, id) or commands.containsText(drops, id)) continue;
            try next.append(arena, id);
        };
        try want.append(arena, .{
            .key = "X-Closes",
            .value = try std.mem.join(arena, ", ", next.items),
        });
    }
    // A commit is written when any of it is new. The base of a revision
    // is no field: with the same head it is new when it isn't the same.
    if (!wrote) {
        try k.expectRefs(&.{}, null);
        for (want.items) |w| if (eql(u8, w.key, "X-Revision-Base"))
            return k.fail("left the revision as it was", .{});
        if (!try k.b.restates(t.tip, want.items)) try k.fail("wrote nothing", .{});
        return;
    }
    const pin = try pinOf(arena, t.id, head);
    const c = (try k.commitOn(t, &.{pin})) orelse return;
    try k.block(c, want.items);
    if (isDone(k.b, t.n.state) and !same) try k.fail("recorded a revision of a closed patch", .{});
    try root.expectSubject(arena, k.report, k.cmd(), k.message(), c.message);
}

/// Where a comment is, as trailers, from the file at the commit.
fn anchorTrailers(k: Call, n: NaiveIssue, path: []const u8) Error!?[]const Trailer {
    const arena = k.arena;
    const x = k.x;
    const revision = x.revision orelse currentOf(n) orelse return null;
    const base = baseOf(n, revision) orelse {
        try k.fail("{s} is no revision", .{revision});
        return null;
    };
    var out: std.ArrayList(Trailer) = .empty;
    try out.append(arena, .{ .key = "X-Review-Revision", .value = revision });
    try out.append(arena, .{ .key = "X-Review-Path", .value = path });
    if (x.old_side) try out.append(arena, .{ .key = "X-Review-Side", .value = "old" });
    const files = try filesOf(k.b, if (x.old_side) base else revision);
    const file = files.get(path) orelse {
        try k.fail("there is no {s}", .{path});
        return null;
    };
    const lines = x.lines orelse return out.items;
    const data = k.b.objects.get(file[std.mem.findScalar(u8, file, ' ').? + 1 ..]).?.data;
    const dash = std.mem.findScalar(u8, lines, '-');
    const first = std.fmt.parseInt(usize, lines[0 .. dash orelse lines.len], 10) catch 0;
    const last = if (dash) |d| std.fmt.parseInt(usize, lines[d + 1 ..], 10) catch 0 else first;
    // Files here end in a line feed and have no other line ending.
    var text: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, data, "\n"), '\n');
    var count: usize = 0;
    while (it.next()) |line| {
        count += 1;
        if (count >= first and count <= last) try text.print(arena, "{s}\n", .{line});
    }
    if (first == 0 or last < first or last > count) {
        try k.fail("{s} has {d} lines, no {s}", .{ path, count, lines });
        return null;
    }
    try out.append(arena, .{
        .key = "X-Review-Lines",
        .value = if (first == last)
            try std.fmt.allocPrint(arena, "{d}", .{first})
        else
            try std.fmt.allocPrint(arena, "{d}-{d}", .{ first, last }),
    });
    try out.append(arena, .{
        .key = "X-Review-Anchor",
        .value = try std.fmt.allocPrint(arena, "sha256:{s}", .{&root.sha256Hex(text.items)}),
    });
    return out.items;
}

/// The comment of `t` that `prefix` names, by commit.
fn commentNamed(k: Call, t: Call.Target, prefix: []const u8) Error!?[]const u8 {
    var found: ?[]const u8 = null;
    for (try root.commentCommits(k.arena, k.b, t.tip)) |hex| {
        if (!std.mem.startsWith(u8, hex, prefix)) continue;
        if (found != null) {
            try k.fail("'{s}' names several comments", .{prefix});
            return null;
        }
        found = hex;
    }
    if (found == null) try k.fail("'{s}' names no comment", .{prefix});
    return found;
}

fn expectText(k: Call, message: []const u8, text: []const u8) Allocator.Error!void {
    const got = try commands.textLines(k.arena, message);
    if (!root.sameLines(got, try commands.contentLines(k.arena, text)))
        try k.fail("the text differs:\n{s}", .{message});
}

fn checkComment(k: Call) Error!void {
    const arena = k.arena;
    const x = k.x;
    const t = (try k.target()) orelse return;
    const text = x.text orelse return k.fail("succeeded without a text", .{});
    var want: std.ArrayList(Trailer) = .empty;
    if (x.target) |prefix| try want.append(arena, .{
        .key = "X-Reply-To",
        .value = (try commentNamed(k, t, prefix)) orelse return,
    });
    if (x.path) |path|
        try want.appendSlice(arena, (try anchorTrailers(k, t.n, path)) orelse return);
    const about = want.items.len > 0;
    if (about) try want.append(arena, commands.comment_marker);
    if (!x.as_draft) {
        const c = (try k.commitOn(t, &.{})) orelse return;
        try k.block(c, want.items);
        // Without trailers of ours the text is the whole message.
        if (about) try expectText(k, c.message, text);
        return;
    }
    const now = try draftsOf(k, k.b, t.id);
    const next = try draftsOf(k, k.a, t.id);
    try k.expectRefs(&.{}, try draftRef(arena, t.id));
    // The same again is no second one.
    const added = if (next.len == now.len) next[now.len - 1] else blk: {
        if (next.len != now.len + 1 or !startsWithAll(next, now))
            return k.fail("changed other drafts", .{});
        break :blk next[now.len];
    };
    if (next.len == now.len) {
        if (!startsWithAll(next, now)) try k.fail("changed other drafts", .{});
        for (now) |hex| {
            const c = k.b.commit(hex).?;
            const got = try commands.textLines(arena, c.message);
            if (root.sameLines(got, try commands.contentLines(arena, text))) break;
        } else try k.fail("no draft says that", .{});
        return;
    }
    const c = k.a.commit(added).?;
    if (c.parents.len != 0) try k.fail("a draft has parents", .{});
    try k.checkOwn(c);
    try k.block(c, want.items);
    if (about) try expectText(k, c.message, text);
}

fn startsWithAll(list: []const []const u8, start: []const []const u8) bool {
    if (list.len < start.len) return false;
    for (list[0..start.len], start) |a, b| if (!eql(u8, a, b)) return false;
    return true;
}

fn draftRef(arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ root.draft_prefix, id });
}

/// The drafts of patch `id`, oldest first.
fn draftsOf(k: Call, c: Clone, id: []const u8) Error![]const []const u8 {
    const tip = c.ref(try draftRef(k.arena, id)) orelse return &.{};
    const holder = c.commit(tip) orelse return error.NoRule;
    if (holder.parents.len == 0) try k.fail("a draft ref without drafts", .{});
    const out = try k.arena.alloc([]const u8, holder.parents.len);
    for (holder.parents, out) |p, *hex| hex.* = try p.hexAlloc(k.arena);
    return out;
}

fn checkDrafts(k: Call) Error!void {
    const t = (try k.target()) orelse return;
    const now = try draftsOf(k, k.b, t.id);
    const next = try draftsOf(k, k.a, t.id);
    try k.expectRefs(&.{}, try draftRef(k.arena, t.id));
    const prefix = k.x.target orelse {
        if (now.len == 0) try k.fail("dropped drafts there weren't", .{});
        if (next.len != 0) try k.fail("left drafts", .{});
        return;
    };
    const at = for (now, 0..) |hex, i| {
        if (std.mem.startsWith(u8, hex, prefix)) break i;
    } else return k.fail("'{s}' names no draft", .{prefix});
    if (!startsWithAll(next, now[0..at])) return k.fail("changed other drafts", .{});
    const text = k.x.text orelse {
        if (next.len != now.len - 1 or !startsWithAll(next[at..], now[at + 1 ..]))
            try k.fail("dropped more than the one draft", .{});
        return;
    };
    // One that says what another says is that other one.
    const merged = next.len == now.len - 1;
    if (!merged and next.len != now.len) return k.fail("changed other drafts", .{});
    if (!startsWithAll(next[if (merged) at else at + 1..], now[at + 1 ..]))
        return k.fail("changed other drafts", .{});
    if (merged) return;
    const c = k.a.commit(next[at]).?;
    const old = k.b.commit(now[at]).?;
    try k.checkOwn(c);
    const before = try commands.trailersOf(k.arena, old.message);
    try k.block(c, before.trailers);
    if (before.trailers.len > 0) try expectText(k, c.message, text);
}

fn checkReview(k: Call) Error!void {
    const arena = k.arena;
    const x = k.x;
    const t = (try k.target()) orelse return;
    const drafts = try draftsOf(k, k.b, t.id);
    const says = x.text != null and std.mem.trim(u8, x.text.?, " \t\r\n").len > 0;
    const reviews = says or x.verdict != .comment;
    if (!reviews and drafts.len == 0) return k.fail("succeeded with nothing to say", .{});
    const also: []const root.RefChange = if (drafts.len == 0) &.{} else &.{
        .{ .name = try draftRef(arena, t.id), .old = null, .new = null },
    };
    try k.expectRefs(also, t.name);
    // Newest first: the review, then the drafts as they were.
    var hex: []const u8 = k.a.ref(t.name) orelse "";
    var left = drafts.len + @intFromBool(reviews);
    while (left > 0) : (left -= 1) {
        const c = k.a.commit(hex) orelse return k.fail("wrote no commit", .{});
        if (c.parents.len != 1) return k.fail("wrote something other than comments", .{});
        try k.checkOwn(c);
        hex = try c.parents[0].hexAlloc(arena);
        if (left <= drafts.len) {
            const draft = k.b.commit(drafts[left - 1]).?;
            if (!eql(u8, c.message, draft.message))
                try k.fail("draft {d} became another comment:\n{s}", .{ left, c.message });
            continue;
        }
        const revision = x.revision orelse currentOf(t.n) orelse {
            try k.report.skip("a review of a patch whose current revision isn't named");
            continue;
        };
        if (baseOf(t.n, revision) == null) try k.fail("{s} is no revision", .{revision});
        try k.block(c, &.{
            .{ .key = "X-Review", .value = @tagName(x.verdict) },
            .{ .key = "X-Review-Revision", .value = revision },
            commands.comment_marker,
        });
        if (says) try expectText(k, c.message, x.text.?);
    }
    if (!eql(u8, hex, t.tip)) try k.fail("wrote more than the drafts and a review", .{});
}

fn checkResolve(k: Call) Error!void {
    const t = (try k.target()) orelse return;
    var at = (try commentNamed(k, t, k.x.target orelse "")) orelse return;
    // To the comment the thread began with.
    for (0..t.n.replies.len) |_| for (t.n.replies) |r| if (std.mem.startsWith(u8, r, at)) {
        at = r[at.len + 1 ..];
        break;
    };
    const settle = k.x.sub == .resolve;
    if (commands.containsText(t.n.resolved, at) == settle) return k.expectRefs(&.{}, null);
    const c = (try k.commitOn(t, &.{})) orelse return;
    try k.block(c, &.{
        .{ .key = "X-Event", .value = if (settle) "thread-resolve" else "thread-unresolve" },
        .{ .key = "X-Comment", .value = at },
    });
}

fn checkReviewers(k: Call) Error!void {
    const arena = k.arena;
    const t = (try k.target()) orelse return;
    if (k.x.reviewers.len == 0 and k.x.no_reviewers.len == 0) return k.expectRefs(&.{}, null);
    for (k.x.reviewers) |e| if (root.hasComma(e)) try k.fail("took reviewer '{s}'", .{e});
    const all = try std.mem.concat(arena, []const u8, &.{ t.n.reviewers, k.x.reviewers });
    const next = try commands.assigneeSet(arena, all, k.x.no_reviewers);
    const want: Trailer = .{
        .key = "X-Reviewers",
        .value = try std.mem.join(arena, ", ", next),
    };
    if (try k.b.restates(t.tip, &.{want})) return k.expectRefs(&.{}, null);
    const c = (try k.commitOn(t, &.{})) orelse return;
    try k.block(c, &.{want});
}

fn checkDraft(k: Call) Error!void {
    const t = (try k.target()) orelse return;
    const draft = k.x.sub == .draft;
    // Whatever else it says isn't a draft.
    if (eql(u8, t.n.patch[3], "true") == draft) return k.expectRefs(&.{}, null);
    const c = (try k.commitOn(t, &.{})) orelse return;
    try k.block(c, &.{.{ .key = "X-Draft", .value = if (draft) "true" else "false" }});
}

// ─── What a sync writes, and a merge ───────────────────────────────────

/// A sync, or the one a merge begins with, and what the merge adds.
pub const Step = struct {
    arena: Allocator,
    world: World,
    cmd: []const u8,
    lb: Clone,
    la: Clone,
    /// Null when no remote was asked.
    rb: ?Clone,
    ra: ?Clone,
    /// It looked at the remote's branches.
    follows: bool,
    /// It succeeded, so nothing may be left undone.
    complete: bool,
    /// `patch merge`, with the full ID.
    merge: ?struct { id: []const u8, x: command.Patch } = null,
    report: *Report,

    fn fail(s: Step, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try s.report.fail("{s}: " ++ fmt, .{s.cmd} ++ args);
    }

    /// Where the base branch is that gets merged into, before and after.
    fn before(s: Step) Clone {
        return s.rb orelse s.lb;
    }
    fn after(s: Step) Clone {
        return s.ra orelse s.la;
    }
};

const Made = struct { id: []const u8, hex: []const u8, commit: object.Commit };

/// A patch the step closed as merged.
const Closed = struct { id: []const u8, by: []const u8, closes: []const []const u8 };

/// The commits a step added to issues by itself: a new revision of a
/// patch whose branch moved, a patch closed as merged, an issue it closes.
pub fn checkFollowed(s: Step) Error!void {
    const arena = s.arena;
    var made: std.ArrayList(Made) = .empty;
    for (s.la.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, issue_prefix)) continue;
        var walk = try s.la.walk(r.oid);
        while (walk.stack.items.len > 0) {
            const top = walk.stack.items[walk.stack.items.len - 1];
            const known = s.lb.objects.contains(top) or
                (s.rb != null and s.rb.?.objects.contains(top));
            if (known) {
                _ = walk.stack.pop();
                continue;
            }
            const x = (try walk.next()) orelse break;
            if (x.commit.parents.len != 1) continue;
            const block = try commands.trailersOf(arena, x.commit.message);
            // checkSync knows what a purge rewrites.
            if (valueOf(block, "X-Rewritten-From") != null) continue;
            try made.append(arena, .{
                .id = r.name[issue_prefix.len..],
                .hex = x.hex,
                .commit = x.commit,
            });
        }
    }
    var closed: std.ArrayList(Closed) = .empty;
    for (made.items) |m| {
        const block = try commands.trailersOf(arena, m.commit.message);
        try root.checkIdentity(s.world, m.commit, s.report);
        const n = try s.la.naive(try m.commit.parents[0].hexAlloc(arena));
        if (!isActive(s.la, n)) try s.fail("wrote to {s}, which is closed", .{m.id});
        if (s.merge) |x| if (x.x.dry_run) try s.fail("a dry run wrote to {s}", .{m.id});
        if (valueOf(block, "X-Revision")) |head| {
            if (!s.follows) try s.fail("recorded a revision of {s}", .{m.id});
            try checkRecorded(s, m, n, block, head);
        } else if (eql(u8, valueOf(block, "Reason") orelse "", "merged")) {
            const by = valueOf(block, "Fixed-By") orelse "";
            try checkMerged(s, m, n, block, by);
            try closed.append(arena, .{ .id = m.id, .by = by, .closes = try closesOf(arena, n) });
        } else if (!eql(u8, valueOf(block, "Reason") orelse "", "completed")) {
            try s.fail("wrote to {s}:\n{s}", .{ m.id, m.commit.message });
        }
    }
    for (made.items) |m| {
        const block = try commands.trailersOf(arena, m.commit.message);
        if (!eql(u8, valueOf(block, "Reason") orelse "", "completed")) continue;
        const by = valueOf(block, "Fixed-By") orelse "";
        try root.expectBlock(s.report, s.cmd, block, &.{
            .{ .key = "State", .value = "closed" },
            .{ .key = "Fixed-By", .value = by },
            .{ .key = "Reason", .value = "completed" },
        });
        for (closed.items) |c| {
            if (eql(u8, c.by, by) and commands.containsText(c.closes, m.id)) break;
        } else try s.fail("closed {s}, which no patch it merged closes", .{m.id});
    }
    if (s.complete) for (closed.items) |c| for (c.closes) |id| {
        const n = (try naiveOf(s.la, id)) orelse continue;
        if (isActive(s.la, n) and !try hasOpenBelow(s.la, id))
            try s.fail("merged {s} and left {s} open", .{ c.id, id });
    };
    if (s.complete and s.follows) try checkLeftBehind(s);
}

fn valueOf(block: commands.Block, key: []const u8) ?[]const u8 {
    return issuez.format.trailers.lastValue(block, key);
}

fn hasOpenBelow(c: Clone, top: []const u8) Error!bool {
    var seen: std.ArrayList([]const u8) = .empty;
    try seen.append(c.arena, top);
    var i: usize = 0;
    while (i < seen.items.len) : (i += 1) for (c.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, issue_prefix)) continue;
        const n = try c.naive(r.oid);
        const id = r.name[issue_prefix.len..];
        if (!eql(u8, n.parentInEffect(), seen.items[i])) continue;
        if (commands.containsText(seen.items, id)) continue;
        if (isActive(c, n)) return true;
        try seen.append(c.arena, id);
    };
    return false;
}

/// The last thing a sync saw patch `id`'s branch at, as this clone knows.
fn followedRef(c: Clone, id: []const u8) Allocator.Error!?[]const u8 {
    const name = "refs/issuez-sync/" ++ remote ++ "/followed/patches/";
    return c.ref(try std.mem.concat(c.arena, u8, &.{ name, id }));
}

/// A new revision is what the patch's branch is on the remote now, and it
/// moved since this clone looked, or continues the patch.
fn checkRecorded(
    s: Step,
    m: Made,
    n: NaiveIssue,
    block: commands.Block,
    head: []const u8,
) Error!void {
    const from = valueOf(block, "X-Revision-Base") orelse "";
    try root.expectBlock(s.report, s.cmd, block, &.{
        .{ .key = "X-Revision", .value = head },
        .{ .key = "X-Revision-Base", .value = from },
    });
    if (!n.isPatch()) return s.fail("recorded a revision of issue {s}", .{m.id});
    const rb = s.rb orelse return;
    const there = (try branch(rb, n.patch[2])) orelse "";
    if (!eql(u8, there, head)) try s.fail(
        "recorded {s} of {s}, whose branch is at {s}",
        .{ head, m.id, there },
    );
    const now = currentOf(n) orelse return;
    if (eql(u8, now, head)) try s.fail("recorded {s} of {s} again", .{ head, m.id });
    const continues = try root.isAncestorIn(s.la, now, head);
    const last = try followedRef(s.lb, m.id);
    const moved = if (last) |l| !eql(u8, l, head) else continues;
    if (!moved) try s.fail("recorded {s} of {s}, which didn't move", .{ head, m.id });
    const tip = (try branch(rb, n.patch[1])) orelse
        return s.fail("recorded a revision of {s} without a base", .{m.id});
    if (try root.isAncestorIn(s.la, head, tip)) {
        // Merged already: on what the base was then.
        if (!try root.isAncestorIn(s.la, from, head) or eql(u8, from, head))
            try s.fail("{s} isn't based on {s}", .{ head, from });
    } else if (!commands.containsText(try mergeBases(s.la, tip, head), from))
        try s.fail("{s} is no merge base of {s}", .{ from, head });
}

/// The patch's current revision is in its base branch, and `by` is what
/// brought it there: found there, or merged by this very step.
fn checkMerged(
    s: Step,
    m: Made,
    n: NaiveIssue,
    block: commands.Block,
    by: []const u8,
) Error!void {
    const head = valueOf(block, "X-Merged-Revision") orelse "";
    try root.expectBlock(s.report, s.cmd, block, &.{
        .{ .key = "State", .value = "closed" },
        .{ .key = "Fixed-By", .value = by },
        .{ .key = "Reason", .value = "merged" },
        .{ .key = "X-Merged-Revision", .value = head },
    });
    if (!n.isPatch()) return s.fail("closed issue {s} as merged", .{m.id});
    if (currentOf(n)) |now| if (!eql(u8, now, head))
        try s.fail("merged {s} of {s}, whose revision is {s}", .{ head, m.id, now });
    const old = (try branch(s.before(), n.patch[1])) orelse
        return s.fail("merged {s} without a base", .{m.id});
    const new = (try branch(s.after(), n.patch[1])) orelse
        return s.fail("merged {s} and its base is gone", .{m.id});
    if (try root.isAncestorIn(s.after(), head, old)) {
        // Opened again with what its base has: only something new closes it.
        if (eql(u8, n.patch[5], head)) try s.fail("merged {s} of {s} again", .{ head, m.id });
        const first = try firstWith(s.after(), head, old);
        if (!eql(u8, first, by)) try s.fail(
            "{s} was merged by {s}, not {s}",
            .{ m.id, first, by },
        );
        return;
    }
    const mine = s.merge orelse return s.fail("closed {s}, whose base lacks {s}", .{ m.id, head });
    if (!eql(u8, mine.id, m.id)) return s.fail("merged {s} unasked", .{m.id});
    // Not one a sync brought meanwhile, which nobody looked at.
    if (try lookedAt(s)) |r| if (!eql(u8, r, head)) try s.fail("merged another revision", .{});
    if (!eql(u8, by, new)) try s.fail("merged by {s}, the base is at {s}", .{ by, new });
    if (try obstacle(s, n)) |why| try s.fail("merged {s} although {s}", .{ m.id, why });
    try checkBuilt(s, m.id, n, .{ .old = old, .new = new, .head = head, .x = mine.x });
}

/// The revision a `patch merge` is about: named, or the one here then.
fn lookedAt(s: Step) Error!?[]const u8 {
    const mine = s.merge.?;
    if (mine.x.revision) |r| return r;
    return currentOf((try naiveOf(s.lb, mine.id)) orelse return null);
}

/// Why a patch as `n` reads can't be merged, or not without `--force`.
fn obstacle(s: Step, n: NaiveIssue) Error!?[]const u8 {
    if (!isActive(s.la, n)) return "it is closed";
    if (eql(u8, n.patch[3], "true")) return "it is a draft";
    if (n.revisions.len == 0) return "it has no commits";
    if (s.merge.?.x.force) return null;
    for (n.standing) |v| if (std.mem.find(u8, v, " request-changes ") != null)
        return "changes are requested";
    for (n.blocked_by) |id| {
        if (!commands.isUuidShape(id)) continue;
        const tip = s.la.ref(try std.mem.concat(s.arena, u8, &.{ issue_prefix, id })) orelse
            continue;
        // One the merge closes was open before.
        if (isActive(s.la, try s.la.naive(tip))) return "it is blocked";
        const top = s.la.commit(tip).?;
        const known = s.lb.objects.contains(tip) or
            (s.rb != null and s.rb.?.objects.contains(tip));
        const block = try commands.trailersOf(s.arena, top.message);
        const closes = commands.containsText(n.closes, id) and
            eql(u8, valueOf(block, "Reason") orelse "", "completed");
        if (!known and closes) return "it is blocked by what it closes";
    }
    return null;
}

const Built = struct {
    /// The base branch before and after, and the revision merged.
    old: []const u8,
    new: []const u8,
    head: []const u8,
    x: command.Patch,
};

/// The base branch is `m.old` with the patch's change, in the way asked.
fn checkBuilt(s: Step, id: []const u8, n: NaiveIssue, m: Built) Error!void {
    const arena = s.arena;
    const c = s.after();
    if (m.x.strategy == .@"ff-only") {
        if (!eql(u8, m.new, m.head)) try s.fail("--ff-only wrote a commit", .{});
        if (!try root.isAncestorIn(c, m.old, m.head)) try s.fail("--ff-only went back", .{});
        return;
    }
    const top = c.commit(m.new).?;
    if ((try mergeBases(c, m.old, m.head)).len == 0)
        try s.fail("merged what has nothing in common with the base", .{});
    if (m.x.strategy == .rebase) return checkRebased(s, m);
    const squash = m.x.strategy == .squash;
    const parents: []const []const u8 = if (squash) &.{m.old} else &.{ m.old, m.head };
    var same = top.parents.len == parents.len;
    if (same) for (top.parents, parents) |p, w| {
        if (!eql(u8, p.hex().slice(), w)) same = false;
    };
    if (!same) return s.fail("--{t} wrote a commit with other parents", .{m.x.strategy});
    const files = try filesOf(c, m.new);
    for (try mergeBases(c, m.old, m.head)) |base| {
        const want = (try mergeFiles(
            arena,
            try filesOf(c, base),
            try filesOf(c, m.old),
            try filesOf(c, m.head),
        )) orelse continue;
        if (sameFiles(want, files)) break;
    } else try s.fail("the merge has other files than both sides give", .{});

    const block = try commands.trailersOf(arena, top.message);
    const subject = try commands.subjectOf(arena, top.message);
    const given = m.x.text != null and std.mem.trim(u8, m.x.text.?, " \t\r\n").len > 0;
    const default = if (squash)
        n.title
    else
        try std.fmt.allocPrint(arena, "Merge patch {s}: {s}", .{ id[0..7], n.title });
    const want = try commands.subjectOf(arena, if (given) m.x.text.? else default);
    if (!eql(u8, subject, want)) try s.fail("'{s}', expected '{s}'", .{ subject, want });
    if (!squash) return root.checkIdentity(s.world, top, s.report);

    // By the first commit's author, the others named.
    if (!eql(u8, top.committer.email, s.world.identity.email))
        try s.fail("the squashed commit is committed by {s}", .{top.committer.email});
    var authors: std.ArrayList([]const u8) = .empty;
    for (try commitsSince(c, m.old, m.head)) |hex| {
        const one = c.commit(hex).?;
        if (one.parents.len > 1 or commands.containsText(authors.items, one.author.email)) continue;
        try authors.append(arena, one.author.email);
    }
    for (authors.items) |email| {
        if (eql(u8, top.author.email, email)) continue;
        const angle = try std.fmt.allocPrint(arena, "<{s}>", .{email});
        for (block.trailers) |t| {
            if (eql(u8, t.key, "Co-authored-by") and std.mem.endsWith(u8, t.value, angle)) break;
        } else try s.fail("the squashed commit doesn't name {s}", .{email});
    }
    if (!commands.containsText(authors.items, top.author.email))
        try s.fail("{s} wrote none of the commits", .{top.author.email});
    const linear = try isLinear(c, m.old, m.head);
    if (linear and !eql(u8, top.author.email, authors.items[0]))
        try s.fail("the squashed commit isn't by the first author", .{});
}

/// No merges, so the commits have one order.
fn isLinear(c: Clone, base: []const u8, head: []const u8) Error!bool {
    for (try commitsSince(c, base, head)) |hex|
        if (c.commit(hex).?.parents.len > 1) return false;
    return true;
}

/// Each commit again, in order, with its author and message and the change
/// it made; those that change nothing any more left out.
fn checkRebased(s: Step, m: Built) Error!void {
    const arena = s.arena;
    const c = s.after();
    var wrote: std.ArrayList([]const u8) = .empty;
    var at = m.new;
    while (!eql(u8, at, m.old)) {
        const one = c.commit(at) orelse return error.NoRule;
        if (one.parents.len != 1) return s.fail("--rebase left a merge", .{});
        try wrote.insert(arena, 0, at);
        at = try one.parents[0].hexAlloc(arena);
    }
    if (!try isLinear(c, m.old, m.head))
        return s.report.skip("the order of rebased commits, of a branch with merges");
    var files = try filesOf(c, m.old);
    var i: usize = 0;
    for (try commitsSince(c, m.old, m.head)) |hex| {
        const one = c.commit(hex).?;
        const was = try filesOf(c, try one.parents[0].hexAlloc(arena));
        const is = try filesOf(c, hex);
        const next = (try mergeFiles(arena, was, files, is)) orelse
            return s.fail("--rebase of {s} conflicts", .{hex});
        if (sameFiles(next, files) and !sameFiles(was, is)) continue;
        files = next;
        if (i == wrote.items.len) return s.fail("--rebase left out {s}", .{hex});
        const got = c.commit(wrote.items[i]).?;
        i += 1;
        if (!eql(u8, got.message, one.message) or
            !eql(u8, got.author.email, one.author.email) or got.author.time != one.author.time)
            try s.fail("--rebase changed who or what of {s}", .{hex});
        if (!sameFiles(try filesOf(c, wrote.items[i - 1]), files))
            try s.fail("--rebase changed the change of {s}", .{hex});
    }
    if (i != wrote.items.len) try s.fail("--rebase wrote {d} commits too many", .{
        wrote.items.len - i,
    });
}

/// After a sync: no open patch it knew before is behind its branch, or has
/// its commits in its base.
fn checkLeftBehind(s: Step) Error!void {
    const rb = s.rb orelse return;
    for (s.la.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, issue_prefix)) continue;
        const id = r.name[issue_prefix.len..];
        const was = (try naiveOf(s.lb, id)) orelse continue;
        const n = try s.la.naive(r.oid);
        if (!n.isPatch() or !isActive(s.la, n) or !was.isPatch() or !isActive(s.lb, was)) continue;
        // The branches it asked for were those it had then.
        if (!eql(u8, was.patch[1], n.patch[1]) or !eql(u8, was.patch[2], n.patch[2])) continue;
        const pinned = for (s.lb.clone.refs) |p| {
            if (std.mem.startsWith(u8, p.name, root.pin_prefix) and
                std.mem.startsWith(u8, p.name[root.pin_prefix.len..], id)) break true;
        } else false;
        if (!pinned) continue;
        const now = currentOf(n) orelse continue;
        if (s.la.commit(now) == null) continue;
        const tip = (try branch(rb, n.patch[1])) orelse continue;
        // Merged with it before and opened again: a new one counts.
        if (!eql(u8, n.patch[5], now) and try root.isAncestorIn(s.la, now, tip))
            try s.fail("left {s} open, whose base has {s}", .{ id, now });
        if (n.patch[2].len == 0) continue;
        const head = (try branch(rb, n.patch[2])) orelse continue;
        if (eql(u8, head, now)) continue;
        const continues = try root.isAncestorIn(s.la, now, head);
        const last = (try followedRef(s.lb, id)) orelse if (continues) now else continue;
        if (eql(u8, last, head)) continue;
        // It knows it already: the branch is behind what was recorded here.
        const known = baseOf(n, head) != null or try root.isAncestorIn(s.la, head, now);
        if (known and !eql(u8, last, now)) continue;
        if (try root.isAncestorIn(s.la, head, tip)) continue;
        if ((try mergeBases(s.la, tip, head)).len == 0) continue;
        try s.fail("left {s} at {s}, its branch is at {s}", .{ id, now, head });
    }
}

/// The branches of both sides, and the patch, after a `patch merge`.
pub fn checkMerge(s: Step, exit_code: u8) Error!void {
    const mine = s.merge.?;
    const x = mine.x;
    const arena = s.arena;
    const done = exit_code == 0 and !x.dry_run;
    const n = (try naiveOf(s.la, mine.id)) orelse {
        // The sync brought its purge.
        const tomb = try root.purge.of(s.la, mine.id);
        const purged = tomb != null and tomb.?.issue;
        if (exit_code == 0 or !purged) try s.fail("{s} is gone", .{mine.id});
        return;
    };
    const base = branchName(n.patch[1]);
    const head = branchName(n.patch[2]);
    var by: []const u8 = "";
    var merged: []const u8 = "";
    if (done) {
        const tip = s.la.ref(try std.mem.concat(arena, u8, &.{ issue_prefix, mine.id })).?;
        const tip_moved = if (base) |name|
            !sameText(try branch(s.before(), name), try branch(s.after(), name))
        else
            false;
        var walk = try s.la.walk(tip);
        while (try walk.next()) |c| {
            if (s.lb.objects.contains(c.hex)) continue;
            const block = try commands.trailersOf(arena, c.commit.message);
            if (!eql(u8, valueOf(block, "Reason") orelse "", "merged")) continue;
            by = valueOf(block, "Fixed-By") orelse "";
            merged = valueOf(block, "X-Merged-Revision") orelse "";
        }
        if (by.len == 0 or !isDone(s.la, n.state))
            try s.fail("merged {s} and left it open", .{mine.id});
        if (s.ra) |ra| {
            const there = ra.ref(try std.mem.concat(arena, u8, &.{ issue_prefix, mine.id }));
            // Quarantined there, only what is found merged is closed here.
            if (!sameText(there, tip) and (tip_moved or !try isQuarantined(s)))
                try s.fail("the remote has another {s}", .{mine.id});
        }
    } else if (exit_code != 0) try checkRefused(s, n);

    const sides = [_]struct { ?Clone, ?Clone }{ .{ s.lb, s.la }, .{ s.rb, s.ra } };
    for (sides, 0..) |side, i| {
        const b = side[0] orelse continue;
        const a = side[1].?;
        // The branch merged into: checkMerged says what it may be.
        const target = (i == 1) == (s.rb != null);
        for (try foreignChanges(arena, b, a)) |ch| {
            const name = branchName(ch.name) orelse ch.name;
            if (!done or !std.mem.startsWith(u8, ch.name, heads_prefix)) {
                try s.fail("changed {s}", .{ch.name});
            } else if (base != null and eql(u8, name, base.?)) {
                if (target) continue;
                if (ch.old == null or !sameText(ch.new, by) or
                    !try root.isAncestorIn(a, ch.old.?, by))
                    try s.fail("moved the {s} here, not forward to the merge", .{ch.name});
            } else if (!x.delete_branch or head == null or !eql(u8, name, head.?) or
                ch.new != null or !eql(u8, ch.old.?, merged) or
                try isNeeded(s.la, mine.id, name))
                try s.fail("changed {s}", .{ch.name});
        }
        if (!done) continue;
        // What had to move.
        if (base) |name| if (!target) if (try branch(b, name)) |old| {
            const now = (try branch(a, name)).?;
            if (try root.isAncestorIn(a, old, by) and !try root.isAncestorIn(a, by, now))
                try s.fail("left the {s} here behind the merge", .{name});
        };
        if (x.delete_branch) if (head) |name| {
            const at = (try branch(a, name)) orelse continue;
            const checked_out = i == 0 and eql(u8, branchName(a.clone.head) orelse "", name);
            const needed = try isNeeded(s.la, mine.id, name);
            if (eql(u8, at, merged) and !checked_out and !needed)
                try s.fail("left {s}, which is merged", .{name});
        };
    }
}

/// Another open patch than `id` comes from that branch or goes into it.
fn isNeeded(c: Clone, id: []const u8, name: []const u8) Error!bool {
    for (c.clone.refs) |r| {
        if (!std.mem.startsWith(u8, r.name, issue_prefix) or
            eql(u8, r.name[issue_prefix.len..], id)) continue;
        const n = try c.naive(r.oid);
        if (!n.isPatch() or !isActive(c, n)) continue;
        for (n.patch[1..3]) |at| if (eql(u8, branchName(at) orelse "", name)) return true;
    }
    return false;
}

fn foreignChanges(arena: Allocator, b: Clone, a: Clone) Allocator.Error![]const root.RefChange {
    var out: std.ArrayList(root.RefChange) = .empty;
    for (try root.refChanges(arena, b, a)) |ch|
        if (!root.isOwnedRef(ch.name)) try out.append(arena, ch);
    return out.items;
}

fn isQuarantined(s: Step) Allocator.Error!bool {
    const prefix = "refs/issuez-sync/" ++ remote ++ "/quarantined/issues/";
    return s.la.ref(try std.mem.concat(s.arena, u8, &.{ prefix, s.merge.?.id })) != null;
}

/// Refused, so there has to be a reason.
fn checkRefused(s: Step, n: NaiveIssue) Error!void {
    const x = s.merge.?.x;
    const c = s.after();
    if (!n.isPatch() or try obstacle(s, n) != null) return;
    const head = (try lookedAt(s)) orelse return;
    if (currentOf(n)) |now| if (!eql(u8, now, head)) return;
    if (baseOf(n, head) == null) return;
    const base = (try branch(c, n.patch[1])) orelse return;
    // A dry run says what its branch has now, and records nothing.
    if (x.dry_run) if (try branch(c, n.patch[2])) |there| if (!eql(u8, there, head)) return;
    const here = s.la;
    // Fetched, if it could be.
    if (here.commit(head) == null or here.commit(base) == null) return;
    if (try root.isAncestorIn(here, head, base)) return;
    if (x.strategy == .@"ff-only" and !try root.isAncestorIn(here, base, head)) return;
    if (try isQuarantined(s)) return;
    // Nothing in common; and of several bases it matters which is used.
    const bases = try mergeBases(here, base, head);
    if (bases.len == 0 or bases.len > 1 and x.strategy != .rebase) return;
    if (x.strategy == .rebase) {
        if (!try isLinear(here, base, head)) return;
        var files = try filesOf(here, base);
        const start = files;
        var kept = false;
        for (try commitsSince(here, base, head)) |hex| {
            const one = here.commit(hex).?;
            if (one.parents.len == 0) return;
            const was = try filesOf(here, try one.parents[0].hexAlloc(s.arena));
            const is = try filesOf(here, hex);
            files = (try mergeFiles(s.arena, was, files, is)) orelse return;
            if (sameFiles(was, is)) kept = true;
        }
        if (sameFiles(files, start) and !kept) return;
        return s.fail("refused {s}, which can be rebased", .{s.merge.?.id});
    }
    const was = try filesOf(here, bases[0]);
    const ours = try filesOf(here, base);
    const next = (try mergeFiles(s.arena, was, ours, try filesOf(here, head))) orelse return;
    if (x.strategy == .squash and sameFiles(next, ours)) return;
    try s.fail("refused {s}, which can be merged", .{s.merge.?.id});
}
