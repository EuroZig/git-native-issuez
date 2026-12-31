//! What developers do to the code's branches between the commands
//! `git-issue-fuzz` runs: commits, amends, merges, pushes, fetches. And
//! the `git issue patch` commands on them.

const std = @import("std");
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const oracle = @import("oracle");

const object = issuez.backend.object;
const GitSim = issuez.backend.GitSim;
const World = GitSim.World;
const Oid = object.Oid;
const Patch = oracle.command.Patch;

const branches = [_][]const u8{ "main", "main", "v1", "fix", "fix", "feature/x" };
const topics = [_][]const u8{ "fix", "fix", "feature/x" };
const files = [_][]const u8{ "a.txt", "src/b.txt", "c.txt" };
const heads = "refs/heads/";

pub const Error = Allocator.Error || error{ModelMismatch};

fn pick(rand: std.Random, pool: []const []const u8) []const u8 {
    return pool[rand.uintLessThan(usize, pool.len)];
}

fn oneIn(rand: std.Random, n: u8) bool {
    return rand.uintLessThan(u8, n) == 0;
}

/// One change to the branches of a clone, or of the hub through it. Says
/// what it did, for the statistics. No command of ours may do such things
/// unasked, so the caller checks nothing here.
pub fn step(
    arena: Allocator,
    rand: std.Random,
    world: *World,
    clone_index: usize,
    hub_index: usize,
) Error![]const u8 {
    if (branchOf(world.clones[hub_index], "main") == null)
        return begin(arena, world, hub_index);
    var sim = GitSim.init(arena, world, clone_index) catch return error.ModelMismatch;
    var head = world.clones[clone_index].head;
    const s: Step = .{
        .arena = arena,
        .rand = rand,
        .sim = &sim,
        .hub = world.clones[hub_index],
        .head = &head,
    };
    const did = s.run() catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.ModelMismatch,
    };
    sim.commit() catch return error.ModelMismatch;
    const clones = try arena.dupe(World.Clone, world.clones);
    clones[clone_index].head = head;
    world.clones = clones;
    return did;
}

fn branchOf(clone: World.Clone, name: []const u8) ?[]const u8 {
    for (clone.refs) |r| if (std.mem.startsWith(u8, r.name, heads) and
        std.mem.eql(u8, r.name[heads.len..], name)) return r.oid;
    return null;
}

/// The first commit, on the hub's main.
fn begin(arena: Allocator, world: *World, hub_index: usize) Error![]const u8 {
    var hub = GitSim.init(arena, world, hub_index) catch return error.ModelMismatch;
    const oid = write(arena, &hub, &.{}, "First\n", .{ "Ann", "ann@e.x" }, &.{
        .{ files[0], "one\ntwo\nthree\n" },
        .{ files[1], "b\n" },
    }) catch return error.ModelMismatch;
    hub.updateRefs(&.{.{ .name = heads ++ "main", .op = .{ .create = oid } }}) catch
        return error.ModelMismatch;
    hub.commit() catch return error.ModelMismatch;
    return "(code: first commit)";
}

const File = struct { []const u8, []const u8 };

fn write(
    arena: Allocator,
    sim: *GitSim,
    parents: []const Oid,
    message: []const u8,
    who: struct { []const u8, []const u8 },
    all: []const File,
) !Oid {
    const by: object.Signature = .{
        .name = who[0],
        .email = who[1],
        .time = (try sim.identity(arena)).author.time,
        .tz_offset_minutes = 120,
    };
    const commit: object.Commit = .{
        .tree = try treeOf(arena, sim, all),
        .parents = parents,
        .author = by,
        .committer = by,
        .message = message,
    };
    return sim.writeObject(.commit, try commit.serializeAlloc(arena));
}

/// `src/` is the one directory.
fn treeOf(arena: Allocator, sim: *GitSim, all: []const File) !Oid {
    var top: std.ArrayList(object.Tree.Entry) = .empty;
    var src: std.ArrayList(object.Tree.Entry) = .empty;
    for (all) |f| {
        const blob = try sim.writeObject(.blob, f[1]);
        if (std.mem.startsWith(u8, f[0], "src/")) {
            try src.append(arena, .{ .name = f[0]["src/".len..], .oid = blob });
        } else try top.append(arena, .{ .name = f[0], .oid = blob });
    }
    if (src.items.len > 0) try top.append(arena, .{
        .name = "src",
        .oid = try sim.writeObject(.tree, try object.Tree.serializeAlloc(arena, src.items)),
        .mode = object.Tree.Entry.dir_mode,
    });
    if (top.items.len == 0) return object.emptyTree(sim.objectFormat());
    return sim.writeObject(.tree, try object.Tree.serializeAlloc(arena, top.items));
}

const Step = struct {
    arena: Allocator,
    rand: std.Random,
    sim: *GitSim,
    hub: World.Clone,
    /// The branch checked out.
    head: *[]const u8,

    fn run(s: Step) ![]const u8 {
        const name = pick(s.rand, &branches);
        return switch (s.rand.uintLessThan(u8, 12)) {
            0, 1, 2, 3, 4 => blk: {
                // Topics mostly: main moves by merges too.
                const on = if (oneIn(s.rand, 4)) name else pick(s.rand, &topics);
                const tip = try s.tipOf(on) orelse break :blk "(code: no commit)";
                for (0..s.rand.intRangeAtMost(usize, 1, 2)) |i|
                    try s.commitOn(on, if (i == 0) tip else (try s.here(on)).?);
                if (!oneIn(s.rand, 3)) _ = try s.push(on, false);
                break :blk "(code: commit)";
            },
            5 => blk: {
                const tip = (try s.here(name)) orelse break :blk "(code: no commit)";
                const parents = (try s.commitAt(tip)).parents;
                if (parents.len == 0) break :blk "(code: no commit)";
                try s.commitOn(name, parents[0]);
                _ = try s.push(name, true);
                break :blk "(code: amend)";
            },
            6, 7 => if (try s.push(name, oneIn(s.rand, 4))) "(code: push)" else "(code: no push)",
            8 => blk: {
                try s.fetch();
                break :blk "(code: fetch)";
            },
            9 => blk: {
                // A topic into main by hand, or main into a topic.
                const topic = pick(s.rand, &topics);
                try s.fetch();
                const into, const from = if (s.rand.boolean())
                    .{ "main", topic }
                else
                    .{ topic, "main" };
                if (!try s.merge(into, from)) break :blk "(code: no merge)";
                _ = try s.push(into, false);
                break :blk "(code: merge)";
            },
            10 => blk: {
                // Another branch here: what a patch without --head proposes.
                s.head.* = try s.ref(name);
                break :blk "(code: switch)";
            },
            else => blk: {
                const gone = pick(s.rand, &topics);
                const tip = Oid.parseHex(s.sim.objectFormat(), branchOf(s.hub, gone) orelse
                    break :blk "(code: no delete)") catch unreachable;
                const dst = try s.ref(gone);
                _ = try s.sim.pushLeased(s.arena, "origin", &.{
                    .{ .src = null, .dst = dst, .expect = tip },
                });
                break :blk "(code: delete)";
            },
        };
    }

    fn commitAt(s: Step, oid: Oid) !object.Commit {
        const o = (try s.sim.readObject(s.arena, oid)).?;
        return object.Commit.parse(s.arena, s.sim.objectFormat(), o.data);
    }

    fn ref(s: Step, name: []const u8) ![]const u8 {
        return std.mem.concat(s.arena, u8, &.{ heads, name });
    }

    fn here(s: Step, name: []const u8) !?Oid {
        return s.sim.resolveRef(try s.ref(name));
    }

    fn there(s: Step, name: []const u8) !?Oid {
        const all = "refs/remotes/origin/";
        return s.sim.resolveRef(try std.mem.concat(s.arena, u8, &.{ all, name }));
    }

    /// The branch, or where one that isn't there would begin.
    fn tipOf(s: Step, name: []const u8) !?Oid {
        if (try s.here(name)) |tip| return tip;
        try s.fetch();
        return try s.there(name) orelse try s.there("main");
    }

    fn set(s: Step, name: []const u8, to: Oid) !void {
        const old = try s.here(name);
        try s.sim.updateRefs(&.{.{ .name = try s.ref(name), .op = if (old) |o|
            .{ .update = .{ .new = to, .old = o } }
        else
            .{ .create = to } }});
    }

    fn fetch(s: Step) !void {
        try s.sim.fetch(
            s.arena,
            "origin",
            &.{"+refs/heads/*:refs/remotes/origin/*"},
            .{ .prune = true },
        );
    }

    /// False when refused.
    fn push(s: Step, name: []const u8, force: bool) !bool {
        const src = try s.ref(name);
        if (try s.sim.resolveRef(src) == null) return false;
        const old: ?Oid = if (branchOf(s.hub, name)) |hex|
            Oid.parseHex(s.sim.objectFormat(), hex) catch unreachable
        else
            null;
        if (!force) if (old) |o| {
            if (!s.sim.objects.contains(o)) return false;
            if (!try s.sim.isAncestor(o, (try s.sim.resolveRef(src)).?)) return false;
        };
        const got = try s.sim.pushLeased(s.arena, "origin", &.{
            .{ .src = src, .dst = src, .expect = old },
        });
        return !got.rejected();
    }

    /// A commit on `parent` that changes a file, the branch's tip then.
    fn commitOn(s: Step, name: []const u8, parent: Oid) !void {
        var all: std.ArrayList(File) = .empty;
        for (try s.filesAt(parent)) |f| try all.append(s.arena, f);
        const path = pick(s.rand, &files);
        const n = s.rand.uintLessThan(u8, 4);
        const at = for (all.items, 0..) |f, i| {
            if (std.mem.eql(u8, f[0], path)) break i;
        } else null;
        // Few versions, so branches make the same change now and then.
        const text = switch (n) {
            0 => "one\ntwo\n",
            1 => "one\n2\nthree\n",
            else => try std.fmt.allocPrint(s.arena, "one\n{d}\n", .{s.rand.uintLessThan(u8, 50)}),
        };
        if (oneIn(s.rand, 12)) {
            // An empty commit: git keeps those.
        } else if (at) |i| {
            if (oneIn(s.rand, 6) and all.items.len > 1)
                _ = all.orderedRemove(i)
            else
                all.items[i][1] = text;
        } else try all.append(s.arena, .{ path, text });
        const message = pick(s.rand, &.{
            "Change it\n",
            "Fix the crash\n\nIt was null.\n",
            "Tidy up\n",
        });
        const Who = struct { []const u8, []const u8 };
        const who: Who = if (oneIn(s.rand, 3)) .{ "Bob", "bob@e.x" } else .{ "Ann", "ann@e.x" };
        const oid = try write(
            s.arena,
            s.sim,
            &.{parent},
            message,
            .{ who[0], who[1] },
            all.items,
        );
        try s.set(name, oid);
    }

    fn filesAt(s: Step, commit: Oid) ![]File {
        var out: std.ArrayList(File) = .empty;
        const top = (try s.commitAt(commit)).tree;
        try s.addFiles(&out, top, "");
        return out.items;
    }

    fn addFiles(s: Step, out: *std.ArrayList(File), tree: Oid, dir: []const u8) !void {
        const o = (try s.sim.readObject(s.arena, tree)) orelse return;
        for (try object.Tree.parse(s.arena, s.sim.objectFormat(), o.data)) |e| {
            const path = try std.mem.concat(s.arena, u8, &.{ dir, e.name });
            if (e.isDir()) try s.addFiles(out, e.oid, "src/") else try out.append(s.arena, .{
                path,
                (try s.sim.readObject(s.arena, e.oid)).?.data,
            });
        }
    }

    fn merge(s: Step, into: []const u8, from: []const u8) !bool {
        const theirs = (try s.there(from)) orelse return false;
        const ours = (try s.there(into)) orelse return false;
        if (try s.sim.isAncestor(theirs, ours)) return false;
        // Fast-forwarded now and then.
        if (s.rand.boolean() and try s.sim.isAncestor(ours, theirs)) {
            try s.set(into, theirs);
            return true;
        }
        const merged = try s.sim.mergeCommits(s.arena, .{ .ours = ours, .theirs = theirs });
        if (merged != .tree) return false;
        const by: object.Signature = .{
            .name = "Ann",
            .email = "ann@e.x",
            .time = (try s.sim.identity(s.arena)).author.time,
            .tz_offset_minutes = 0,
        };
        const commit: object.Commit = .{
            .tree = merged.tree,
            .parents = &.{ ours, theirs },
            .author = by,
            .committer = by,
            .message = "Merge by hand\n",
        };
        const data = try commit.serializeAlloc(s.arena);
        try s.set(into, try s.sim.writeObject(.commit, data));
        return true;
    }
};

// ─── git issue patch ───────────────────────────────────────────────────

const Command = oracle.Command;
const NaiveIssue = oracle.commands.NaiveIssue;

const texts = [_][]const u8{
    "Why?",
    "Looks good.",
    "One line\n\nand more",
    "State: closed",
    "  ",
    "Nit: null",
};
const people = [_][]const u8{ "rev@e.x", "bo@e.x", "a,b@e.x", "sim@example.invalid" };
const base_pool = [_][]const u8{ "main", "main", "v1", "nope", "refs/heads/main" };
const head_pool = [_][]const u8{ "fix", "fix", "feature/x", "v1", "main", "nope" };
const line_pool = [_][]const u8{ "1", "2", "1-2", "2-3", "2-2", "9", "0", "3-1" };

/// A `git issue patch` command, or a read of patches.
pub fn command(
    arena: Allocator,
    rand: std.Random,
    world: World,
    clone_index: usize,
    ids: []const []const u8,
) Allocator.Error!Command {
    const clone = try oracle.commands.Clone.init(arena, world.format, world.clones[clone_index]);
    const g: Gen = .{ .arena = arena, .rand = rand, .clone = clone, .ids = ids };
    var patches: std.ArrayList([]const u8) = .empty;
    var issues: std.ArrayList(NaiveIssue) = .empty;
    for (ids) |id| {
        const tip = clone.ref(try std.mem.concat(arena, u8, &.{ "refs/issues/", id })).?;
        const n = clone.naive(tip) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NoRule => continue,
        };
        // One any tool made may be without revisions.
        if (!n.isPatch() or (n.revisions.len == 0 and !oneIn(rand, 6))) continue;
        try patches.append(arena, id);
        try issues.append(arena, n);
    }
    if (patches.items.len == 0 or oneIn(rand, if (patches.items.len < 3) 4 else 12))
        return .{ .patch = try g.create() };
    const at = rand.uintLessThan(usize, patches.items.len);
    const id = patches.items[at];
    return g.on(if (rand.boolean()) id else id[0..8], id, issues.items[at]);
}

const Gen = struct {
    arena: Allocator,
    rand: std.Random,
    clone: oracle.commands.Clone,
    ids: []const []const u8,

    fn some(g: Gen, n: u8, pool: []const []const u8) ?[]const u8 {
        return if (pool.len > 0 and oneIn(g.rand, n)) pick(g.rand, pool) else null;
    }

    fn list(g: Gen, n: u8, pool: []const []const u8) ![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (0..2) |_| if (g.some(n, pool)) |v| try out.append(g.arena, v);
        return out.items;
    }

    /// Mostly what can be proposed: the topics there are, for main.
    fn create(g: Gen) !Patch {
        const r = g.rand;
        const wild = oneIn(r, 5);
        var there: std.ArrayList([]const u8) = .empty;
        for (g.clone.clone.refs) |x| for ([_][]const u8{ heads, "refs/remotes/origin/" }) |dir| {
            if (!std.mem.startsWith(u8, x.name, dir)) continue;
            for (topics[1..]) |t| if (std.mem.eql(u8, x.name[dir.len..], t))
                try there.append(g.arena, t);
        };
        return .{
            .sub = .create,
            .title = if (oneIn(r, 3)) null else "Fix the crash",
            .text = g.some(2, &texts),
            .base = if (wild) pick(r, &base_pool) else g.some(2, &.{"main"}),
            .head = if (wild or there.items.len == 0)
                (if (oneIn(r, 5)) null else pick(r, &head_pool))
            else
                pick(r, there.items),
            .as_draft = oneIn(r, 5),
            .closes = try g.list(3, g.ids),
            .reviewers = if (wild) try g.list(4, &people) else try g.list(4, people[0..2]),
        };
    }

    /// The commits of `prefix`'s history that are comments, and what
    /// isn't there.
    fn comments(g: Gen, id: []const u8) ![]const []const u8 {
        const tip = g.clone.ref(try std.mem.concat(g.arena, u8, &.{ "refs/issues/", id })).?;
        const found = try oracle.commentCommits(g.arena, g.clone, tip);
        return if (found.len == 0 or oneIn(g.rand, 10)) &.{"ffffffff"} else found;
    }

    fn drafts(g: Gen, id: []const u8) ![]const []const u8 {
        const name = try std.mem.concat(g.arena, u8, &.{ "refs/issuez-drafts/", id });
        const holder = g.clone.commit(g.clone.ref(name) orelse return &.{}) orelse return &.{};
        const out = try g.arena.alloc([]const u8, holder.parents.len);
        for (holder.parents, out) |p, *hex| hex.* = try p.hexAlloc(g.arena);
        return out;
    }

    fn on(g: Gen, name: []const u8, id: []const u8, n: NaiveIssue) Allocator.Error!Command {
        const r = g.rand;
        const revisions = try g.arena.alloc([]const u8, n.revisions.len);
        for (n.revisions, revisions) |text, *hex|
            hex.* = text[0..std.mem.findScalar(u8, text, ' ').?];
        const Pick = enum { read, update, comment, resolve, review, drafts, fields, state, merge };
        const drafted = (try g.drafts(id)).len > 0;
        const what = r.enumValue(Pick);
        return .{ .patch = switch (if (what == .drafts and !drafted) .merge else what) {
            .read => return .{ .read = try g.read(name, revisions) },
            .update => .{
                .sub = .update,
                .id = name,
                .text = g.some(3, &texts),
                .base = g.some(5, &base_pool),
                .head = g.some(4, &head_pool),
                .closes = try g.list(5, g.ids),
                .no_closes = try g.list(6, if (r.boolean()) n.closes else g.ids),
            },
            .comment => blk: {
                var x: Patch = .{
                    .sub = .comment,
                    .id = name,
                    .text = pick(r, &texts),
                    .as_draft = oneIn(r, 2),
                };
                if (oneIn(r, 4)) {
                    x.target = pick(r, try g.comments(id));
                } else if (!oneIn(r, 4)) {
                    x.path = pick(r, &(files ++ .{"none.txt"}));
                    if (!oneIn(r, 4)) x.lines = pick(r, &line_pool);
                    x.old_side = oneIn(r, 4);
                    x.revision = g.some(4, revisions);
                }
                break :blk x;
            },
            .resolve => .{
                .sub = if (oneIn(r, 3)) .unresolve else .resolve,
                .id = name,
                .target = pick(r, try g.comments(id)),
            },
            .review => .{
                .sub = .review,
                .id = name,
                .verdict = r.enumValue(@FieldType(Patch, "verdict")),
                .text = g.some(2, &texts),
                .revision = g.some(4, revisions),
            },
            .drafts => blk: {
                const all = try g.drafts(id);
                const some_draft = all.len > 0 and !oneIn(r, 5);
                const one: ?[]const u8 = if (some_draft) pick(r, all)[0..12] else null;
                break :blk .{
                    .sub = .drafts,
                    .id = name,
                    .target = one,
                    .text = if (one != null and r.boolean()) pick(r, &texts) else null,
                };
            },
            .fields => switch (r.uintLessThan(u8, 3)) {
                0 => .{
                    .sub = .reviewers,
                    .id = name,
                    .reviewers = try g.list(2, &people),
                    .no_reviewers = try g.list(3, &people),
                },
                1 => .{ .sub = .ready, .id = name },
                else => .{ .sub = if (oneIn(r, 3)) .draft else .ready, .id = name },
            },
            .state => .{
                .sub = if (oneIn(r, 3)) .close else .reopen,
                .id = name,
                .text = g.some(3, &texts),
            },
            .merge => .{
                .sub = .merge,
                .id = name,
                .text = g.some(4, &texts),
                .strategy = r.enumValue(Patch.Strategy),
                .force = oneIn(r, 3),
                .no_remote = oneIn(r, 6),
                .delete_branch = oneIn(r, 3),
                .dry_run = oneIn(r, 8),
                .revision = g.some(6, revisions),
            },
        } };
    }

    fn read(g: Gen, name: []const u8, revisions: []const []const u8) ![]const []const u8 {
        const a = g.arena;
        const any = if (revisions.len > 0) pick(g.rand, revisions) else "1";
        const range = try std.fmt.allocPrint(a, "1..{s}", .{any});
        return switch (g.rand.uintLessThan(u8, 9)) {
            0 => a.dupe([]const u8, &.{ "patch", "ls", "--all" }),
            1 => a.dupe([]const u8, &.{ "patch", "ls", "--review-requested", "me" }),
            2 => a.dupe([]const u8, &.{ "patch", "show", name }),
            3 => a.dupe([]const u8, &.{ "patch", "diff", name }),
            4 => a.dupe([]const u8, &.{ "patch", "diff", name, "--range", range }),
            5 => a.dupe([]const u8, &.{ "patch", "diff", name, "--stat", "--revision", any }),
            6 => a.dupe([]const u8, &.{ "patch", "comments", name, "--at", any }),
            7 => a.dupe([]const u8, &.{ "patch", "comments", name }),
            else => a.dupe([]const u8, &.{ "show", name }),
        };
    }
};
