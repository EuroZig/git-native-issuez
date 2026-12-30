//! The mirror's property test (1babce5): a hub on GitSim and two forges
//! in memory, random edits on all three each round, failures injected
//! into the forges' calls (before or after their effect), and a mirror run.
//! After clean runs every forge shows the hub, a further run writes
//! nothing, nothing is doubled and nothing is in conflict. Losing the
//! mirror state changes none of that.
//!
//! `zig build test` runs a few short seeds; `zig build ci` a long one
//! (test/mirror_sim.zig, ISSUEZ_MIRROR_ROUNDS and ISSUEZ_MIRROR_SEED).

const std = @import("std");
const Allocator = std.mem.Allocator;
const GitSim = @import("../backend/GitSim.zig");
const FakeForge = @import("../import/FakeForge.zig");
const TestRepo = @import("../engine/test_repo.zig").TestRepo;
const repo_mod = @import("../engine/repo.zig");
const mirror_mod = @import("Mirror.zig");
const text = @import("text.zig");
const ic = @import("../import/contract.zig");
const HubIssue = @import("../model/issue.zig").Issue;

const M = mirror_mod.Mirror(GitSim, FakeForge);
const people = [_][]const u8{ "ada", "bob", "carol" };
const label_pool = [_][]const u8{ "bug", "ui", "docs" };

pub const Report = struct {
    rounds: u32,
    runs: u32,
    failed_runs: u32,
    issues: usize,
};

pub const Failure = error{
    NotConverged,
    NotQuiet,
    Duplicate,
    Conflict,
};

const World = struct {
    fx: TestRepo = .{},
    arena: Allocator = undefined,
    repo: repo_mod.Repo(GitSim) = undefined,
    forges: [2]FakeForge = undefined,
    targets: [2]M.Target = undefined,
    rand: std.Random = undefined,
    serial: u32 = 0,

    fn setUp(w: *World, seed: u64) !void {
        w.arena, _, w.repo = try w.fx.open(seed);
        w.forges[0] = .init(w.arena);
        w.forges[0].repo = .{
            .forge = .github,
            .host = "github.com",
            .owner = "acme",
            .name = "app",
        };
        w.forges[0].uploads = false;
        w.forges[1] = .init(w.arena);
        w.forges[1].sub_issues = false;
        // The forges keep the hub's time (`syncClocks`).
        for (&w.forges) |*f| f.clock = w.repo.backend.world.clock.now;
        // Pull requests take numbers on GitHub: numbers differ.
        w.forges[0].next_number = 3;
        w.targets = .{
            .{ .name = "github", .forge = &w.forges[0], .is_default = true },
            .{ .name = "codeberg", .forge = &w.forges[1] },
        };
    }

    fn run(w: *World) !mirror_mod.Result {
        return w.runWith(.{});
    }

    fn runOnly(w: *World, only: []const mirror_mod.Only) !mirror_mod.Result {
        return w.runWith(.{ .only = only });
    }

    fn runWith(w: *World, options: mirror_mod.Options) !mirror_mod.Result {
        // A run's own writes there are later than its listing began, as
        // with real clocks: the hub's runs ahead a minute a commit here.
        w.syncClocks();
        var m = M.init(w.repo, &w.targets);
        var o = options;
        // No mass guard in the way: deletes aren't among the edits.
        o.max_writes = 10_000;
        return m.run(w.arena, o);
    }

    /// An event's issue: one here by its ID, or one on a forge by its
    /// number.
    fn someIssue(w: *World) !?mirror_mod.Only {
        if (w.rand.boolean()) {
            const hub = try w.hubIssues();
            if (hub.len == 0) return null;
            return .{ .issue = w.pick(@import("../model/issue.zig").Issue, hub).id };
        }
        const k = w.rand.uintLessThan(usize, w.forges.len);
        const i = liveIssue(&w.forges[k], w.rand) orelse return null;
        return .{ .forge = .{ .target = w.targets[k].name, .number = i.number } };
    }

    fn name(w: *World, comptime prefix: []const u8) ![]const u8 {
        w.serial += 1;
        return std.fmt.allocPrint(w.arena, prefix ++ " {d}", .{w.serial});
    }

    fn pick(w: *World, comptime T: type, items: []const T) T {
        return items[w.rand.uintLessThan(usize, items.len)];
    }

    fn hubIssues(w: *World) ![]const @import("../model/issue.zig").Issue {
        return w.repo.loadAll(w.arena);
    }

    fn liveIssue(f: *FakeForge, rand: std.Random) ?*FakeForge.Issue {
        var live: usize = 0;
        for (f.list.items) |i| live += @intFromBool(!i.deleted and !i.pull_request);
        if (live == 0) return null;
        var k = rand.uintLessThan(usize, live);
        for (f.list.items) |*i| {
            if (i.deleted or i.pull_request) continue;
            if (k == 0) return i;
            k -= 1;
        }
        return null;
    }

    /// One random edit somewhere.
    fn edit(w: *World) !void {
        const who = w.pick([]const u8, &people);
        switch (w.rand.uintLessThan(u8, 11)) {
            10 => try w.outsider(),
            0 => _ = try w.repo.create(w.arena, .{
                .title = try w.name("Hub issue"),
                .body = "Found here.",
            }, .{}),
            1, 2 => {
                const hub = try w.hubIssues();
                if (hub.len == 0) return;
                const h = w.pick(@TypeOf(hub[0]), hub);
                switch (w.rand.uintLessThan(u8, 6)) {
                    5 => _ = try w.repo.edit(w.arena, h.id, .{ .locked = !h.locked }, .{}),
                    0 => {
                        const t = try w.name("Renamed");
                        _ = try w.repo.edit(w.arena, h.id, .{ .title = t }, .{});
                    },
                    4 => {
                        // A parent, or a blocker; the hub may refuse (a cycle).
                        const o = w.pick(@TypeOf(hub[0]), hub);
                        const spec: repo_mod.EditSpec = if (w.rand.boolean())
                            .{ .parent = .{ .set = o.id } }
                        else
                            .{ .add_blocked_by = &.{o.id} };
                        _ = w.repo.edit(w.arena, h.id, spec, .{}) catch {};
                    },
                    1 => if (w.rand.boolean() and h.labels.len > 0) {
                        const spec: repo_mod.EditSpec = .{ .remove_labels = h.labels[0..1] };
                        _ = try w.repo.edit(w.arena, h.id, spec, .{});
                    } else {
                        _ = try w.repo.edit(w.arena, h.id, .{
                            .add_labels = &.{w.pick([]const u8, &label_pool)},
                        }, .{});
                    },
                    2 => _ = try w.repo.comment(w.arena, h.id, .{
                        .text = try w.name("Hub comment"),
                    }, .{}),
                    else => _ = try w.repo.edit(w.arena, h.id, .{
                        .description = try w.name("Body from the hub"),
                    }, .{}),
                }
            },
            3 => _ = try w.forges[w.rand.uintLessThan(usize, 2)].openBy(
                who,
                try w.name("Forge issue"),
                "Found there.",
            ),
            else => {
                const k = w.rand.uintLessThan(usize, 2);
                const f = &w.forges[k];
                const i = liveIssue(f, w.rand) orelse return;
                switch (w.rand.uintLessThan(u8, 7)) {
                    6 => try f.lock(w.arena, i.number, !i.locked, null),
                    4 => {
                        // A comment there edited.
                        const live = for (i.comments.items) |*c| {
                            if (!c.deleted) break c;
                        } else return;
                        const keep = text.strip(live.body);
                        if (keep.marker != null) return; // A copy: its author edits here.
                        live.body = try w.name("Edited there");
                        live.updated = f.tick();
                        i.updated = live.updated;
                    },
                    5 => {
                        const x = try f.by(i.number, who, .labels);
                        if (x.labels.len > 0) x.labels = x.labels[1..];
                    },
                    0 => {
                        const x = try f.by(i.number, who, .title);
                        x.title = try w.name("Renamed there");
                    },
                    1 => {
                        const x = try f.by(i.number, who, .labels);
                        var l: std.ArrayList([]const u8) = .empty;
                        try l.appendSlice(w.arena, x.labels);
                        const add = w.pick([]const u8, &label_pool);
                        for (l.items) |y| if (std.mem.eql(u8, y, add)) return;
                        try l.append(w.arena, add);
                        x.labels = l.items;
                    },
                    2 => {
                        const nm = try w.name("Forge comment");
                        _ = try f.commentBy(i.number, who, nm);
                    },
                    else => {
                        const x = try f.by(i.number, who, .state);
                        x.state = if (x.state == .open) .closed else .open;
                        x.state_reason = if (x.state == .closed) .completed else null;
                    },
                }
            },
        }
    }

    fn syncClocks(w: *World) void {
        const now = w.repo.backend.world.clock.now;
        for (&w.forges) |*f| f.clock = @max(f.clock, now);
    }

    /// Someone who isn't the mirror marks an issue or a comment on a forge
    /// as a copy of one here (linked or not, or of nothing): it must stay
    /// theirs, never claim the hub's.
    fn outsider(w: *World) !void {
        const hub = try w.hubIssues();
        const f = &w.forges[w.rand.uintLessThan(usize, 2)];
        // Sent from a clone (a UUID new here), or the same one again.
        var target: []const u8 = if (w.rand.boolean())
            "8a1c0000-0000-4000-8000-00000000dead"
        else
            try std.fmt.allocPrint(w.arena, "8a1c0000-0000-4000-8000-{x:0>12}", .{
                w.rand.int(u48),
            });
        var comment_oid: []const u8 = "0123456789abcdef0123456789abcdef01234567";
        if (hub.len > 0) {
            const h = w.pick(@TypeOf(hub[0]), hub);
            target = h.id;
            for (h.comments) |c| if (c.kind == .comment) {
                const hex = c.oid.hex();
                comment_oid = try w.arena.dupe(u8, hex.slice());
            };
        }
        // Sometimes behind a decoy: the claim is the second marker.
        const decoy = if (w.rand.boolean()) "<!-- git-issue:issue=decoy -->\n" else "";
        if (w.rand.boolean()) {
            const marker = "{s}<!-- git-issue:issue={s} -->\nClaimed.";
            const body = try std.fmt.allocPrint(w.arena, marker, .{ decoy, target });
            _ = try f.openBy("eve", try w.name("Eve's"), body);
        } else {
            const i = liveIssue(f, w.rand) orelse return;
            const marker = "{s}<!-- git-issue:comment={s} -->\n{s}";
            const body = try std.fmt.allocPrint(w.arena, marker, .{
                decoy, comment_oid, try w.name("Eve says"),
            });
            _ = try f.commentBy(i.number, "eve", body);
        }
    }

    fn writes(w: *const World) u32 {
        return w.forges[0].writes + w.forges[1].writes;
    }

    /// Runs until a run writes nothing, at most `limit` times.
    fn settle(w: *World, limit: u32, report: *Report) !void {
        var n: u32 = 0;
        while (n < limit) : (n += 1) {
            const before = w.writes();
            const tip = try hubTips(w);
            const r = try w.run();
            report.runs += 1;
            var applied: u32 = 0;
            for (r.pulled) |p| applied += p.applied + p.imported;
            if (r.stopped) |e| return broke(error.NotConverged, "a clean run stopped: {t}", .{e});
            for (r.failures) |x| {
                return broke(error.NotConverged, "a clean run failed: {s} {t} {s}", .{
                    x.target, x.err, x.problem,
                });
            }
            // A close Forgejo holds is refused, by design; nothing else.
            for (r.pushed) |p| for (p.failures) |x| if (!x.refused) {
                return broke(error.NotConverged, "a clean push failed: {s} {t} {s}", .{
                    p.target, x.err, x.problem,
                });
            };
            if (w.writes() == before and applied == 0 and tip == try hubTips(w)) {
                // The run after a quiet one writes no state either (but for
                // the time of a full listing, once a day: none due here).
                const states = try stateTips(w);
                _ = try w.runWith(.{ .full_every = std.math.maxInt(i64) });
                report.runs += 1;
                if (states != try stateTips(w))
                    return broke(error.NotQuiet, "an idle run wrote a mirror state", .{});
                // Every edit here moves an issue's update time: a full
                // listing finds nothing the listings of changes missed.
                const hub_tip = try hubTips(w);
                const full = try w.runWith(.{ .full = true });
                report.runs += 1;
                var found: u32 = 0;
                for (full.pulled) |p| found += p.applied + p.imported;
                if (w.writes() != before or found > 0 or hub_tip != try hubTips(w))
                    return broke(error.NotQuiet, "a full listing found what the last missed", .{});
                return;
            }
        }
        return error.NotQuiet;
    }

    /// An open blocker or child of `h` on forge `f`: Forgejo holds its close.
    fn openDependency(w: *World, f: *FakeForge, hub: []const HubIssue, h: HubIssue) bool {
        for (hub) |o| {
            if (o.deleted or w.repo.isDone(o)) continue;
            const there = for (o.provider_ids) |pid| {
                if (f.repo.numberOf(pid) != null) break true;
            } else false;
            if (!there) continue;
            const child = if (o.parent) |p| std.mem.eql(u8, p, h.id) else false;
            const blocks = for (h.blocked_by) |b| {
                if (std.mem.eql(u8, b, o.id)) break true;
            } else false;
            if (child or blocks) return true;
        }
        return false;
    }

    /// A fingerprint of every mirror state ref's tip.
    fn stateTips(w: *World) !u64 {
        var h = std.hash.Wyhash.init(0);
        for (try w.repo.backend.listRefs(w.arena, "refs/issuez-mirror/")) |e| {
            h.update(e.name);
            h.update(&e.oid.bytes);
        }
        return h.final();
    }

    /// Every ref: issues, milestones, attachments, the mirror states.
    fn allRefs(w: *World) !u64 {
        var h = std.hash.Wyhash.init(0);
        for (try w.repo.backend.listRefs(w.arena, "refs/")) |r| {
            h.update(r.name);
            h.update(&r.oid.bytes);
        }
        return h.final();
    }

    /// A fingerprint of every issue ref's tip.
    fn hubTips(w: *World) !u64 {
        var h = std.hash.Wyhash.init(0);
        for (try w.hubIssues()) |i| h.update(&i.tip.bytes);
        return h.final();
    }

    fn check(w: *World) !void {
        const hub = try w.hubIssues();
        var live: usize = 0;
        for (hub) |h| {
            if (h.deleted) continue;
            live += 1;
            if (h.conflicts.len > 0) return broke(error.Conflict, "{s}", .{h.title});
        }
        for (&w.forges) |*f| {
            const host = f.repo.host;
            if (f.count() != live)
                return broke(error.Duplicate, "{s}: {d} there, {d} here", .{
                    host, f.count(), live,
                });
            for (hub) |h| {
                if (h.deleted) continue;
                const copy = try copyOf(w, f, h);
                const n = copy.number;
                if (!std.mem.eql(u8, std.mem.trim(u8, copy.title, " "), h.title))
                    return broke(error.NotConverged, "{s} #{d}: title {s}, here {s}", .{
                        host, n, copy.title, h.title,
                    });
                const body = text.strip(copy.body).text;
                if (!std.mem.eql(u8, body, std.mem.trim(u8, h.description, " \t\r\n")))
                    return broke(error.NotConverged, "{s} #{d}: body [{s}], here [{s}]", .{
                        host, n, body, h.description,
                    });
                if (h.locked != copy.locked)
                    return broke(error.NotConverged, "{s} #{d}: locked {}, here {}", .{
                        host, n, copy.locked, h.locked,
                    });
                const closed = w.repo.isDone(h);
                // Forgejo holds the close of an issue whose dependencies
                // (its blockers, its children) are open.
                const held = closed and copy.state == .open and !f.sub_issues and
                    openDependency(w, f, hub, h);
                if (closed != (copy.state == .closed) and !held)
                    return broke(error.NotConverged, "{s} #{d}: {t}, here closed {}", .{
                        host, n, copy.state, closed,
                    });
                if (!sameSet(copy.labels, h.labels))
                    return broke(error.NotConverged, "{s} #{d}: labels {any}, here {any}", .{
                        host, n, copy.labels, h.labels,
                    });
                // Locked: comments from here wait for the unlock.
                if (!h.locked) {
                    var texts: usize = 0;
                    for (h.comments) |c| texts += @intFromBool(c.kind == .comment and !c.deleted);
                    var there: usize = 0;
                    for (copy.comments.items) |c| there += @intFromBool(!c.deleted);
                    if (texts != there)
                        return broke(error.Duplicate, "{s} #{d}: {d} comments, here {d}", .{
                            host, n, there, texts,
                        });
                    try w.checkComments(f, h, copy);
                }
                try w.checkRelations(f, h, copy, hub);
            }
        }
    }

    /// The same texts, up to marker and header.
    fn checkComments(w: *World, f: *FakeForge, h: anytype, copy: *FakeForge.Issue) !void {
        var here: std.ArrayList([]const u8) = .empty;
        for (h.comments) |c| if (c.kind == .comment and !c.deleted) {
            const t = try c.currentText(w.arena);
            try here.append(w.arena, std.mem.trim(u8, t, " \t\r\n"));
        };
        var there: std.ArrayList([]const u8) = .empty;
        for (copy.comments.items) |c| if (!c.deleted) {
            try there.append(w.arena, text.strip(c.body).text);
        };
        const lt = struct {
            fn lt(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lt;
        std.mem.sort([]const u8, here.items, {}, lt);
        std.mem.sort([]const u8, there.items, {}, lt);
        for (here.items, there.items) |a, b| if (!std.mem.eql(u8, a, b)) {
            return broke(error.NotConverged, "{s} #{d}: comment [{s}], here [{s}]", .{
                f.repo.host, copy.number, b, a,
            });
        };
    }

    /// Blockers, and sub-issues (on Forgejo dependencies of the parent).
    fn checkRelations(
        w: *World,
        f: *FakeForge,
        h: anytype,
        copy: *FakeForge.Issue,
        hub: anytype,
    ) !void {
        var want_blocked: std.ArrayList(u64) = .empty;
        for (h.blocked_by) |b| for (hub) |o| if (std.mem.eql(u8, o.id, b)) {
            try want_blocked.append(w.arena, (try copyOf(w, f, o)).number);
        };
        var want_kids: std.ArrayList(u64) = .empty;
        for (hub) |o| if (o.parent) |p| if (std.mem.eql(u8, p, h.id)) {
            try want_kids.append(w.arena, (try copyOf(w, f, o)).number);
        };
        const kids_there = if (f.sub_issues) copy.kids.items else &.{};
        var deps: std.ArrayList(u64) = .empty;
        try deps.appendSlice(w.arena, want_blocked.items);
        if (f.sub_issues) {
            if (!sameNumbers(kids_there, want_kids.items)) {
                return error.NotConverged;
            }
        } else for (want_kids.items) |k| {
            if (std.mem.findScalar(u64, deps.items, k) == null) try deps.append(w.arena, k);
        }
        if (!sameNumbers(copy.blockers.items, deps.items)) {
            return error.NotConverged;
        }
    }

    fn copyOf(w: *World, f: *FakeForge, h: anytype) !*FakeForge.Issue {
        _ = w;
        var found: ?*FakeForge.Issue = null;
        for (h.provider_ids) |pid| if (f.repo.numberOf(pid)) |n| {
            const i = f.get(n) orelse continue;
            if (found) |x| if (x != i) return error.Duplicate;
            found = i;
        };
        return found orelse broke(error.NotConverged, "no copy of {s} on {s}", .{
            h.title, f.repo.host,
        });
    }
};

/// What broke, said before the error goes up.
fn broke(err: Failure, comptime fmt: []const u8, args: anytype) Failure {
    std.debug.print("mirror simulation: " ++ fmt ++ "\n", args);
    return err;
}

fn sameNumbers(a: []const u64, b: []const u64) bool {
    for (a) |x| if (std.mem.findScalar(u64, b, x) == null) return false;
    for (b) |x| if (std.mem.findScalar(u64, a, x) == null) return false;
    return true;
}

fn sameSet(a: []const []const u8, b: []const []const u8) bool {
    for (a) |x| {
        const in = for (b) |y| {
            if (std.mem.eql(u8, x, y)) break true;
        } else false;
        if (!in) return false;
    }
    for (b) |y| {
        const in = for (a) |x| {
            if (std.mem.eql(u8, x, y)) break true;
        } else false;
        if (!in) return false;
    }
    return true;
}

/// `rounds` rounds on `seed`; an error names the invariant that broke.
pub fn simulate(seed: u64, rounds: u32) !Report {
    var w: World = .{};
    defer w.fx.deinit();
    try w.setUp(seed);
    var prng: std.Random.DefaultPrng = .init(seed);
    w.rand = prng.random();
    var report: Report = .{ .rounds = rounds, .runs = 0, .failed_runs = 0, .issues = 0 };
    var round: u32 = 0;
    while (round < rounds) : (round += 1) {
        // The forges' clocks catch up with the hub's, as real ones keep
        // the same time: a listing of changes reaches what changed since.
        w.syncClocks();
        const edits = 1 + w.rand.uintLessThan(u32, 4);
        for (0..edits) |_| try w.edit();
        // Sometimes an event's run first: one issue.
        if (w.rand.uintLessThan(u8, 3) == 0) if (try w.someIssue()) |o| {
            _ = try w.runOnly(&.{o});
            report.runs += 1;
        };
        // A dry run writes nothing: no forge, no issue, no mirror state.
        {
            const writes = w.writes();
            const refs = try World.allRefs(&w);
            _ = try w.runWith(.{ .dry_run = true });
            report.runs += 1;
            if (w.writes() != writes or refs != try World.allRefs(&w))
                return broke(error.NotQuiet, "a dry run wrote", .{});
        }
        // A failure at some call of one forge, before or after its effect.
        const crash = w.rand.uintLessThan(u8, 2) == 0;
        if (crash) {
            const f = &w.forges[w.rand.uintLessThan(usize, 2)];
            f.fail_at = .{
                .call = f.calls + w.rand.uintLessThan(u32, 30),
                .err = error.Network,
                .after = w.rand.boolean(),
            };
        }
        const r = try w.run();
        report.runs += 1;
        if (r.stopped != null or r.failures.len > 0) report.failed_runs += 1;
        for (&w.forges) |*f| f.fail_at = null;
        if (round % 5 == 4) {
            try w.settle(4, &report);
            try w.check();
        }
    }
    try w.settle(4, &report);
    try w.check();
    // A lost state: everything is paired again, nothing doubled.
    for (w.targets) |t| {
        const ref = try std.fmt.allocPrint(w.arena, "refs/issuez-mirror/{s}", .{t.name});
        const tip = (try w.repo.backend.resolveRef(ref)) orelse continue;
        try w.repo.backend.updateRefs(&.{.{ .name = ref, .op = .{ .delete = tip } }});
    }
    try w.settle(4, &report);
    try w.check();
    report.issues = (try w.hubIssues()).len;
    return report;
}

test "mirror simulation: short seeds converge, stay quiet, double nothing" {
    for ([_]u64{ 1, 2, 3, 4 }) |seed| {
        const r = simulate(seed, 30) catch |err| {
            std.debug.print("mirror simulation: seed {d}: {t}\n", .{ seed, err });
            return err;
        };
        try std.testing.expect(r.issues > 0);
    }
}
