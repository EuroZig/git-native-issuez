//! Milestones as objects (decision 8 on 39debbe): the catalog's
//! (`refs/milestones/*`) and each forge's, paired in the mirror state
//! (`state.Milestone`; by name the first time). A run takes what changed
//! on every forge into the catalog first (field by field: the forge's
//! change wins unless the catalog changed it later), then gives every
//! forge the catalog's: name, description, due date, and state (open, or
//! closed for completed and retired).
//!
//! Nothing is deleted. A milestone the forge no longer has is retired
//! here; a retired one is closed on the forges. A milestone only a forge
//! has comes into the catalog.
//!
//! Issues name their milestone by its name on forges: a rename here or
//! there renames it in each forge's issue snapshots too (`renamed`), so
//! the issues don't count as changed.
//!
//! A forge's titles are kept apart (GitHub refuses a second one, open or
//! closed; on Forgejo issues would name either): a catalog milestone whose
//! name one paired with another catalog milestone has there (two clones
//! each made one, or a retired one's) goes as `v2 (2)`, `v2 (3)`, ..., the
//! first title free there, on every forge alike. The snapshot keeps the
//! title sent, and while another catalog milestone has the name, such a
//! form of it is the name's (`titled`): nothing is sent for it, and nothing
//! renamed here. With the name to itself, `v2 (2)` is another name.

const std = @import("std");
const Allocator = std.mem.Allocator;
const ic = @import("../import/contract.zig");
const repo_mod = @import("../engine/repo.zig");
const milestone_mod = @import("../engine/milestone.zig");
const fields_fmt = @import("../format/fields.zig");
const state_mod = @import("state.zig");

const fingerprint = state_mod.fingerprint;

pub fn Sync(comptime B: type, comptime F: type) type {
    return struct {
        const Repo = repo_mod.Repo(B);
        const Catalog = milestone_mod.Catalog(B);
        const Hub = milestone_mod.Milestone;

        pub const Target = struct {
            name: []const u8,
            forge: *F,
            state: *state_mod.State,
            budget: ?*ic.WriteBudget = null,
            /// Writes nothing, here or there: lists them in `planned`.
            dry_run: bool = false,
        };

        pub const Failure = struct {
            target: usize,
            err: anyerror,
            /// The forge's words, after the milestone's name.
            problem: []const u8,
            /// The forge refused this milestone (422); the others went.
            refused: bool = false,
        };
        /// A write a dry run leaves, in words.
        pub const Planned = struct { target: usize, what: []const u8 };

        pub const Outcome = struct {
            /// Per target: its state changed.
            changed: []bool,
            failures: []const Failure,
            /// Catalog milestones made or changed.
            hub_writes: u32 = 0,
            forge_writes: u32 = 0,
            planned: std.ArrayList(Planned) = .empty,
            /// A dry run's: catalog milestones whose change there the pull
            /// planned ("<target> <id>"). The push has nothing of them to
            /// plan to that forge: the run takes the change in first.
            taken: std.StringHashMapUnmanaged(void) = .empty,
        };

        fn takenKey(arena: Allocator, i: usize, id: []const u8) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(arena, "{d} {s}", .{ i, id });
        }

        fn plan(
            arena: Allocator,
            out: *Outcome,
            i: usize,
            comptime fmt: []const u8,
            args: anytype,
        ) Allocator.Error!void {
            try out.planned.append(arena, .{
                .target = i,
                .what = try std.fmt.allocPrint(arena, fmt, args),
            });
        }

        pub const Error = Repo.Error || error{OutOfMemory};

        pub fn run(arena: Allocator, repo: Repo, targets: []const Target) Error!Outcome {
            const cat = Catalog.fromRepo(repo);
            var out: Outcome = .{
                .changed = try arena.alloc(bool, targets.len),
                .failures = &.{},
            };
            @memset(out.changed, false);
            var failures: std.ArrayList(Failure) = .empty;
            const remote = try arena.alloc(?[]const ic.Milestone, targets.len);
            // In.
            for (targets, 0..) |t, i| {
                remote[i] = t.forge.milestones(arena) catch |err| {
                    if (err == error.OutOfMemory) return error.OutOfMemory;
                    try failures.append(arena, .{
                        .target = i,
                        .err = err,
                        .problem = try arena.dupe(u8, t.forge.problem()),
                    });
                    continue;
                };
                try pullOne(arena, cat, targets, i, remote[i].?, &out);
            }
            // Out.
            for (targets, 0..) |t, i| {
                const there = remote[i] orelse continue;
                const all = try cat.list(arena);
                for (all) |m| {
                    pushOne(arena, targets, i, all, m, there, &out) catch |err| {
                        if (err == error.OutOfMemory) return error.OutOfMemory;
                        try failures.append(arena, .{
                            .target = i,
                            .err = err,
                            .problem = try std.fmt.allocPrint(arena, "milestone {s}: {s}", .{
                                m.name, t.forge.problem(),
                            }),
                            .refused = err == error.Rejected,
                        });
                        // One the forge refuses is its own; the budget, a
                        // rate limit, the network end that forge's.
                        switch (err) {
                            error.WriteBudget, error.RateLimited, error.Network => break,
                            // A 403 is the token's: every one would answer it.
                            error.Canceled, error.NotSignedIn, error.Forbidden => break,
                            else => continue,
                        }
                    };
                }
            }
            out.failures = failures.items;
            return out;
        }

        fn dueText(arena: Allocator, d: ?fields_fmt.Date) Allocator.Error!?[]const u8 {
            const date = d orelse return null;
            return try std.fmt.allocPrint(arena, "{f}", .{date});
        }

        fn eqlOpt(a: ?[]const u8, b: ?[]const u8) bool {
            return std.mem.eql(u8, a orelse "", b orelse "");
        }

        fn stateOf(s: fields_fmt.MilestoneStatus) ic.State {
            return if (s == .open) .open else .closed;
        }

        fn snapOf(uuid: []const u8, r: ic.Milestone) state_mod.Milestone {
            return .{
                .uuid = uuid,
                .id = r.id,
                .title = r.title,
                .description = fingerprint(std.mem.trim(u8, r.description, " \t\r\n")),
                .due = r.due,
                .state = r.state,
            };
        }

        /// `name`, else the first `name (n)` no milestone there but `uuid`'s
        /// has: the paired ones by their snapshot, the others as listed.
        fn freeTitle(
            arena: Allocator,
            st: *state_mod.State,
            there: []const ic.Milestone,
            uuid: []const u8,
            name: []const u8,
        ) Allocator.Error![]const u8 {
            // Each milestone takes one title: one of these is free.
            const most = st.milestones.items.len + there.len + 1;
            var n: usize = 1;
            while (n <= most) : (n += 1) {
                const title = if (n == 1)
                    name
                else
                    try std.fmt.allocPrint(arena, "{s} ({d})", .{ name, n });
                const taken = for (st.milestones.items) |m| {
                    if (!std.mem.eql(u8, m.uuid, uuid) and std.mem.eql(u8, m.title, title))
                        break true;
                } else for (there) |r| {
                    if (byId(st, r.id) == null and std.mem.eql(u8, r.title, title)) break true;
                } else false;
                if (!taken) return title;
            }
            unreachable;
        }

        fn byId(st: *state_mod.State, id: u64) ?*state_mod.Milestone {
            for (st.milestones.items) |*m| if (m.id == id) return m;
            return null;
        }

        fn findHub(all: []const Hub, uuid: []const u8) ?Hub {
            for (all) |m| if (std.mem.eql(u8, m.id, uuid)) return m;
            return null;
        }

        /// A catalog milestone not paired on this forge yet for a title
        /// there: `exact`, its name; else one whose title that is (`v2 (2)`,
        /// a lost state's). Of several, the one open or closed as it is
        /// there, else the first; a retired one only as closed there, so a
        /// new open one there isn't closed for it.
        fn unpairedByName(
            st: *state_mod.State,
            all: []const Hub,
            title: []const u8,
            state: ic.State,
            exact: bool,
        ) ?Hub {
            var first: ?Hub = null;
            for (all) |m| {
                const named = if (exact) std.mem.eql(u8, m.name, title) else titled(all, m, title);
                if (!named or st.milestoneOf(m.id) != null) continue;
                if (stateOf(m.status) == state) return m;
                // A retired one only as closed there: an open one is new.
                if (m.status == .retired) continue;
                first = first orelse m;
            }
            return first;
        }

        fn pullOne(
            arena: Allocator,
            cat: Catalog,
            targets: []const Target,
            i: usize,
            there: []const ic.Milestone,
            out: *Outcome,
        ) Error!void {
            const st = targets[i].state;
            var all = try cat.list(arena);
            // Names first, whatever the listing's order: a `v2 (2)` listed
            // before `v2` mustn't take the catalog's first `v2`.
            for (there) |r| if (byId(st, r.id) == null) {
                const m = unpairedByName(st, all, r.title, r.state, true) orelse continue;
                try st.milestones.append(arena, snapOf(m.id, r));
                out.changed[i] = true;
            };
            for (there) |r| {
                const snap = byId(st, r.id) orelse {
                    if (unpairedByName(st, all, r.title, r.state, false)) |m| {
                        // Paired; the catalog's goes out.
                        try st.milestones.append(arena, snapOf(m.id, r));
                    } else if (targets[i].dry_run) {
                        try plan(arena, out, i, "milestone {s}: made here", .{r.title});
                    } else {
                        // A second one with a name here exists anyway: the
                        // forge has it (Forgejo takes two), fsck notes it.
                        const made = try cat.create(arena, .{
                            .name = r.title,
                            .description = r.description,
                            .due = if (r.due) |d| fields_fmt.Date.parse(d) else null,
                            .status = if (r.state == .closed) .completed else .open,
                            .allow_taken_name = true,
                        }, .{});
                        out.hub_writes += 1;
                        try st.milestones.append(arena, snapOf(made.id, r));
                        all = try cat.list(arena);
                    }
                    out.changed[i] = true;
                    continue;
                };
                const h = findHub(all, snap.uuid) orelse {
                    // Gone from the catalog: paired anew next time.
                    removeSnap(st, snap.uuid);
                    out.changed[i] = true;
                    continue;
                };
                var spec: Catalog.EditSpec = .{};
                var any = false;
                // The forge's change wins, unless the catalog's is later.
                const theirs = r.updated >= h.updated;
                const desc = std.mem.trim(u8, r.description, " \t\r\n");
                const hub_due = try dueText(arena, h.due);
                if (!std.mem.eql(u8, r.title, snap.title)) {
                    if (theirs or titled(all, h, snap.title)) {
                        // `v2 (2)` there is still the name `v2` here, while
                        // another has it too.
                        if (!titled(all, h, r.title)) {
                            spec.name = r.title;
                            any = true;
                        }
                    }
                }
                if (!std.mem.eql(u8, &fingerprint(desc), &snap.description)) {
                    const hub_same = std.mem.eql(
                        u8,
                        &fingerprint(std.mem.trim(u8, h.description, " \t\r\n")),
                        &snap.description,
                    );
                    if (theirs or hub_same) {
                        spec.description = desc;
                        any = true;
                    }
                }
                if (!eqlOpt(r.due, snap.due) and (theirs or eqlOpt(hub_due, snap.due))) {
                    if (!eqlOpt(r.due, hub_due)) {
                        spec.due = if (r.due) |d|
                            if (fields_fmt.Date.parse(d)) |x| .{ .set = x } else null
                        else
                            .clear;
                        any = any or spec.due != null;
                    }
                }
                if (r.state != snap.state and (theirs or stateOf(h.status) == snap.state)) {
                    const want: fields_fmt.MilestoneStatus = if (r.state == .open)
                        .open
                    else if (h.status == .retired) .retired else .completed;
                    if (want != h.status) {
                        spec.status = want;
                        any = true;
                    }
                }
                const old_title = snap.title;
                const kept = snap.kept_due and eqlOpt(r.due, snap.due);
                snap.* = snapOf(snap.uuid, r);
                snap.kept_due = kept;
                out.changed[i] = true;
                // Its issues there show the new title, edited here or not.
                if (!std.mem.eql(u8, old_title, r.title))
                    try renamedOn(arena, st, old_title, r.title);
                if (!any) continue;
                if (targets[i].dry_run) {
                    try plan(arena, out, i, "milestone {s}: its change there, here", .{h.name});
                    try out.taken.put(arena, try takenKey(arena, i, h.id), {});
                    continue;
                }
                _ = cat.edit(arena, h.id, spec, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    // Another milestone has the name here: the rest comes
                    // in, the catalog's name (and status) goes out.
                    error.MilestoneNameTaken => rest: {
                        spec.name = null;
                        if (h.status == .retired) spec.status = null;
                        const left = spec.status != null or spec.description != null or
                            spec.due != null;
                        if (!left) continue;
                        break :rest cat.edit(arena, h.id, spec, .{}) catch |e| switch (e) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => continue,
                        };
                    },
                    // Refused here: the catalog's goes out.
                    else => continue,
                };
                out.hub_writes += 1;
                all = try cat.list(arena);
            }
            // Gone there: retired here, never deleted.
            var k: usize = 0;
            while (k < st.milestones.items.len) {
                const s = st.milestones.items[k];
                const still = for (there) |r| {
                    if (r.id == s.id) break true;
                } else false;
                if (still) {
                    k += 1;
                    continue;
                }
                _ = st.milestones.orderedRemove(k);
                out.changed[i] = true;
                const h = findHub(all, s.uuid) orelse continue;
                if (h.status == .retired) continue;
                if (targets[i].dry_run) {
                    const what = "milestone {s}: deleted there, retired here";
                    try plan(arena, out, i, what, .{h.name});
                    try out.taken.put(arena, try takenKey(arena, i, h.id), {});
                    continue;
                }
                _ = cat.edit(arena, h.id, .{
                    .status = .retired,
                    .message = "Retire milestone\n\nIt was deleted on a mirror.",
                }, .{}) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                };
                out.hub_writes += 1;
            }
        }

        fn removeSnap(st: *state_mod.State, uuid: []const u8) void {
            for (st.milestones.items, 0..) |m, n| if (std.mem.eql(u8, m.uuid, uuid)) {
                _ = st.milestones.orderedRemove(n);
                return;
            };
        }

        fn pushOne(
            arena: Allocator,
            targets: []const Target,
            i: usize,
            all: []const Hub,
            m: Hub,
            there: []const ic.Milestone,
            out: *Outcome,
        ) !void {
            const forge = targets[i].forge;
            const st = targets[i].state;
            if (targets[i].dry_run) {
                if (out.taken.contains(try takenKey(arena, i, m.id))) return;
            }
            const due = try dueText(arena, m.due);
            const desc = std.mem.trim(u8, m.description, " \t\r\n");
            const want_state = stateOf(m.status);
            // Its name there, else a title that is it (`v2 (2)`).
            if (st.milestoneOf(m.id) == null) pair: for ([_]bool{ true, false }) |exact| {
                for (there) |r| {
                    const its = if (exact)
                        std.mem.eql(u8, r.title, m.name)
                    else
                        titled(all, m, r.title);
                    // A retired one only as closed there, as in the pull.
                    const named = its and
                        (r.state == stateOf(m.status) or m.status != .retired);
                    if (!named or byId(st, r.id) != null) continue;
                    try st.milestones.append(arena, snapOf(m.id, r));
                    out.changed[i] = true;
                    break :pair;
                }
            };
            const snap = st.milestoneOf(m.id) orelse {
                // A retired one nobody there has seen stays here.
                if (m.status == .retired) return;
                const title = try freeTitle(arena, st, there, m.id, m.name);
                if (targets[i].dry_run)
                    return plan(arena, out, i, "create milestone {s}", .{title});
                if (targets[i].budget) |b| try ic.WriteBudget.before(F, b);
                const made = try forge.createMilestone(arena, .{
                    .title = title,
                    .description = desc,
                    .due = due,
                    .state = want_state,
                });
                out.forge_writes += 1;
                try st.milestones.append(arena, .{
                    .uuid = m.id,
                    .id = made.id,
                    .title = title,
                    .description = fingerprint(desc),
                    .due = due,
                    .state = want_state,
                });
                out.changed[i] = true;
                return;
            };
            var p: ic.MilestonePatch = .{};
            var any = false;
            if (!titled(all, m, snap.title)) {
                // Still `v2 (2)` while the other's rename there is to come.
                const title = try freeTitle(arena, st, there, m.id, m.name);
                if (!std.mem.eql(u8, title, snap.title)) {
                    p.title = title;
                    any = true;
                }
            }
            if (!std.mem.eql(u8, &snap.description, &fingerprint(desc))) {
                p.description = desc;
                any = true;
            }
            // Cleared here, the date Forgejo keeps is no change.
            const kept = due == null and snap.kept_due;
            if (!eqlOpt(snap.due, due) and !kept) {
                p.due = due orelse "";
                any = true;
            }
            if (snap.state != want_state) {
                p.state = want_state;
                any = true;
            }
            if (!any) return;
            if (targets[i].dry_run)
                return plan(arena, out, i, "edit milestone {s}", .{snap.title});
            if (targets[i].budget) |b| try ic.WriteBudget.before(F, b);
            try forge.editMilestone(arena, snap.id, p);
            out.forge_writes += 1;
            const old_title = snap.title;
            // Forgejo can't clear a due date (checked: `due_on: null` and a
            // zero time keep it): its own stays, apart from the catalog's.
            const keeps = due == null and (kept or
                (p.due != null and forge.repository().forge != .github));
            const old_due = snap.due;
            snap.* = .{
                .uuid = m.id,
                .id = snap.id,
                .title = p.title orelse old_title,
                .description = fingerprint(desc),
                .due = if (keeps) old_due else due,
                .state = want_state,
                .kept_due = keeps,
            };
            out.changed[i] = true;
            if (p.title) |new| try renamedOn(arena, targets[i].state, old_title, new);
        }

        /// Issue snapshots naming `old` name `new`: the forge renamed it on
        /// its issues itself.
        fn renamedOn(
            arena: Allocator,
            st: *state_mod.State,
            old: []const u8,
            new: []const u8,
        ) Allocator.Error!void {
            const copy = try arena.dupe(u8, new);
            for (st.issues.items) |*x| if (x.milestone) |ms| {
                if (std.mem.eql(u8, ms, old)) x.milestone = copy;
            };
        }
    };
}

/// `title` is `m`'s on a forge: its name, or `name (n)` when another catalog
/// milestone (a retired one too) has the name, which is what makes one.
/// Else a `Sprint (2)` there is no `Sprint` of the catalog.
fn titled(
    all: []const milestone_mod.Milestone,
    m: milestone_mod.Milestone,
    title: []const u8,
) bool {
    if (std.mem.eql(u8, m.name, title)) return true;
    if (!fits(m.name, title)) return false;
    for (all) |o| {
        if (!std.mem.eql(u8, o.id, m.id) and std.mem.eql(u8, o.name, m.name)) return true;
    }
    return false;
}

/// `title` is `name`, or `name (n)` for an n from 2 on.
pub fn fits(name: []const u8, title: []const u8) bool {
    if (std.mem.eql(u8, title, name)) return true;
    if (!std.mem.startsWith(u8, title, name)) return false;
    const rest = title[name.len..];
    if (rest.len < 4 or !std.mem.startsWith(u8, rest, " (") or rest[2] == '0') return false;
    if (rest[rest.len - 1] != ')') return false;
    const n = std.fmt.parseUnsigned(u32, rest[2 .. rest.len - 1], 10) catch return false;
    return n >= 2;
}

test "fits: the name, or the name with a number from 2 on" {
    try std.testing.expect(fits("v2", "v2"));
    try std.testing.expect(fits("v2", "v2 (2)"));
    try std.testing.expect(fits("v2", "v2 (13)"));
    for ([_][]const u8{ "v2 (1)", "v2 (02)", "v2 ()", "v2 (x)", "v2(2)", "v2 (2) ", "v3" }) |t| {
        try std.testing.expect(!fits("v2", t));
    }
}
