//! Everything that needs all issues at once: the hierarchy, blocking,
//! progress, workflow states, effective milestones and the problems.
//! Patches block and are blocked like issues, but aren't work of their
//! own (format.md §12): no progress counts them.
//!
//! Merges and other tools can produce any graph, so this works on every
//! input and never loops. A parent that is missing, the issue itself or
//! part of a cycle is ignored and reported, and the issue becomes a root.
//! On a cycle every member is reported and the one with the smallest ID is
//! cut loose, so the forest still covers every issue exactly once. Blocker
//! cycles are reported and their issues count as blocked. Nodes deeper
//! than `max_depth` are reported but stay in the tree.

const std = @import("std");
const stableSort = @import("../sort.zig").stable;
const Allocator = std.mem.Allocator;
const issue_model = @import("../model/issue.zig");
const fields_fmt = @import("../format/fields.zig");
const core_fmt = @import("../format/core.zig");
const uuid_fmt = @import("../format/uuid.zig");
const patch_model = @import("../model/patch.zig");
const ic = @import("../import/contract.zig");

const Issue = issue_model.Issue;

pub const Options = struct {
    /// A root has depth 0.
    max_depth: u8 = 8,
    max_progress_leaves: u32 = 2_000,
    /// In order. The first is the state of an open issue without one.
    workflow: []const []const u8 = &fields_fmt.default_workflow,
    /// Every milestone, for effective milestones and their problems. Null
    /// when not known: `X-Milestone-Id`s are then taken as they are, and
    /// no milestone problems are reported.
    milestones: ?[]const MilestoneInfo = null,
    /// Besides `closed`. See `core.State.isDone`.
    done_states: []const []const u8 = &core_fmt.default_done_states,
};

pub const MilestoneInfo = struct {
    id: []const u8,
    status: fields_fmt.MilestoneStatus,
    /// Its current name; "" when not known.
    name: []const u8 = "",
};

pub const Problem = struct {
    id: []const u8,
    kind: Kind,
    /// The missing target, a cycle member, ...
    other: ?[]const u8 = null,
    /// For `invalid_value`.
    key: ?[]const u8 = null,
    value: ?[]const u8 = null,

    /// What `ls --problems` prints: the kind's description, with the other
    /// issue's short ID or the invalid value.
    pub fn format(p: Problem, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (p.kind == .invalid_value) return w.print(
            "{s} '{s}' is not valid and is ignored",
            .{ p.key.?, p.value.? },
        );
        if (p.kind == .duplicate_forge_id) return w.print(
            "{s} is also issue {s}'s forge ID",
            .{ p.value.?, uuid_fmt.shortId(p.other.?) },
        );
        if (p.other) |o| return w.print("{s} ({s})", .{ p.kind.describe(), uuid_fmt.shortId(o) });
        try w.writeAll(p.kind.describe());
    }

    pub const Kind = enum {
        parent_missing,
        parent_self,
        parent_cycle,
        too_deep,
        blocker_missing,
        blocker_self,
        blocker_cycle,
        too_many_leaves,
        invalid_value,
        /// Rules our writes keep, broken by a merge or another tool.
        closed_with_open_descendants,
        open_under_closed_ancestor,
        /// Its parent is deleted. Allowed, restoring is fine.
        parent_deleted,
        /// See model.issue.EventProblem.
        invalid_event,
        /// The target comment isn't here yet.
        pending_event,
        /// The target is a comment of another issue.
        event_in_other_issue,
        /// `X-Milestone-Id` names no milestone we know.
        milestone_missing,
        milestone_retired,
        /// No longer reported: `X-Number` isn't written any more. Kept so
        /// the kinds keep their values.
        duplicate_number,
        /// Open work in a completed milestone.
        open_in_completed_milestone,
        /// Another issue's live `Provider-ID` names the same forge issue
        /// (`value`): `gh#40` names both. Deleted issues don't count.
        duplicate_forge_id,
        /// Its parent is a patch, which has no sub-issues.
        parent_is_patch,

        pub fn describe(k: Kind) []const u8 {
            return switch (k) {
                .parent_missing => "parent not found",
                .parent_self => "is its own parent",
                .parent_cycle => "parent chain loops back",
                .too_deep => "nested deeper than the limit",
                .blocker_missing => "blocker not found",
                .blocker_self => "blocks itself",
                .blocker_cycle => "blockers form a cycle",
                .too_many_leaves => "too many leaves for progress",
                .invalid_value => "invalid value ignored",
                .closed_with_open_descendants => "closed, but has open descendants",
                .open_under_closed_ancestor => "open under a closed ancestor",
                .parent_deleted => "parent is deleted",
                .invalid_event => "event commit can't apply",
                .pending_event => "event waits for a comment not here yet",
                .event_in_other_issue => "event targets a comment of another issue",
                .milestone_missing => "milestone not found",
                .duplicate_number => "another issue has the same number",
                .milestone_retired => "milestone is retired",
                .open_in_completed_milestone => "open in a completed milestone",
                .duplicate_forge_id => "another issue has the same forge ID",
                .parent_is_patch => "parent is a patch",
            };
        }
    };
};

pub const Progress = struct { closed: u32, total: u32 };

const none: u32 = std.math.maxInt(u32);

pub const Projection = struct {
    issues: []const Issue,
    /// Each issue's effective parent, or `none` for roots.
    parent: []const u32,
    children: []const []const u32,
    /// Existing blockers, and the issues this one blocks.
    blockers: []const []const u32,
    blocks: []const []const u32,
    depth: []const u32,
    problems: []const Problem,
    roots: []const u32,
    options: Options,
    index: std.StringHashMapUnmanaged(u32),
    /// Null for none or unresolved.
    milestone: []const ?[]const u8,
    /// Done and total leaves below each issue, uncapped.
    leaves: []const Progress,
    /// `problems` per issue, in the same order.
    problems_of: []const []const Problem,

    /// Over no issues.
    pub const empty: Projection = .{
        .issues = &.{},
        .parent = &.{},
        .children = &.{},
        .blockers = &.{},
        .blocks = &.{},
        .depth = &.{},
        .problems = &.{},
        .roots = &.{},
        .options = .{},
        .index = .empty,
        .milestone = &.{},
        .leaves = &.{},
        .problems_of = &.{},
    };

    pub fn find(p: *const Projection, id: []const u8) ?u32 {
        return p.index.get(id);
    }

    /// `closed` or one of `Options.done_states`.
    pub fn isDone(p: *const Projection, i: u32) bool {
        return p.issues[i].state.isDone(p.options.done_states);
    }

    /// Not done and not deleted: what blocks, and what the open/closed
    /// rules look at.
    pub fn isActive(p: *const Projection, i: u32) bool {
        return !p.isDone(i) and !p.issues[i].deleted;
    }

    /// Open, with at least one open blocker that exists.
    pub fn activelyBlocked(p: *const Projection, i: u32) bool {
        if (!p.isActive(i)) return false;
        for (p.blockers[i]) |b| if (p.isActive(b)) return true;
        return false;
    }

    /// Work a milestone or a progress counts: not deleted, and no patch.
    pub fn isWork(p: *const Projection, i: u32) bool {
        return !p.issues[i].deleted and p.issues[i].kind != .patch;
    }

    /// Why patch `i` shouldn't be merged now, by `rules` and what it waits
    /// for. Whether git can merge it is another question. None for an
    /// issue.
    pub fn patchObstacles(
        p: *const Projection,
        arena: Allocator,
        i: u32,
        rules: patch_model.Rules,
    ) Allocator.Error![]const patch_model.Obstacle {
        const issue = &p.issues[i];
        const patch = &(issue.patch orelse return &.{});
        var out: std.ArrayList(patch_model.Obstacle) = .empty;
        if (!p.isActive(i)) {
            // The rest matters only once it is open again.
            try out.append(arena, .done);
            return out.items;
        }
        if (patch.draft) try out.append(arena, .draft);
        if (patch.current == null) try out.append(arena, .no_revision);
        for (try patch.changeRequests(arena)) |r|
            try out.append(arena, .{ .changes_requested = r });
        const have: u32 = @intCast((try patch.approvals(arena)).len);
        if (have < rules.required_approvals) try out.append(arena, .{
            .approvals = .{ .have = have, .need = rules.required_approvals },
        });
        for (p.blockers[i]) |b| if (p.isActive(b))
            try out.append(arena, .{ .blocked_by = p.issues[b].id });
        return out.items;
    }

    /// The blockers `activelyBlocked` counts.
    pub fn activeBlockers(
        p: *const Projection,
        arena: Allocator,
        i: u32,
    ) Allocator.Error![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        for (p.blockers[i]) |b| if (p.isActive(b)) try out.append(arena, b);
        return out.items;
    }

    /// Done leaves out of all leaves below `i`. Null for a leaf, or over
    /// the leaf limit.
    pub fn progress(p: *const Projection, i: u32) ?Progress {
        const l = p.leaves[i];
        if (l.total == 0 or l.total > p.options.max_progress_leaves) return null;
        return l;
    }

    /// Its own, else the first state. Null when done or deleted: the state
    /// it was closed in waits for nothing (the issue keeps it as written).
    /// A patch has only what it was given.
    pub fn workflow(p: *const Projection, i: u32) ?[]const u8 {
        if (p.issues[i].deleted or p.isDone(i)) return null;
        if (p.issues[i].workflow) |w| return w;
        if (p.issues[i].kind == .patch) return null;
        if (p.options.workflow.len == 0) return null;
        return p.options.workflow[0];
    }

    /// Non-deleted leaves in milestone `id`: what progress and completion
    /// count.
    pub fn milestoneLeaves(
        p: *const Projection,
        arena: Allocator,
        id: []const u8,
    ) Allocator.Error![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        for (p.milestone, 0..) |in, i| {
            const m = in orelse continue;
            if (!p.isWork(@intCast(i))) continue;
            if (!std.mem.eql(u8, m, id)) continue;
            // Like progress: nothing counted below it.
            if (p.leaves[i].total == 0) try out.append(arena, @intCast(i));
        }
        return out.items;
    }

    /// Done leaves out of `milestoneLeaves`.
    pub fn milestoneProgress(
        p: *const Projection,
        arena: Allocator,
        id: []const u8,
    ) Allocator.Error!Progress {
        const leaves = try p.milestoneLeaves(arena, id);
        var closed: u32 = 0;
        for (leaves) |i| {
            if (p.isDone(i)) closed += 1;
        }
        return .{ .closed = closed, .total = @intCast(leaves.len) };
    }

    /// Non-deleted issues in milestone `id`, inherited ones included, no
    /// patches.
    pub fn milestoneIssues(
        p: *const Projection,
        arena: Allocator,
        id: []const u8,
    ) Allocator.Error![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        for (p.milestone, 0..) |in, i| {
            if (!std.mem.eql(u8, in orelse continue, id)) continue;
            if (!p.isWork(@intCast(i))) continue;
            try out.append(arena, @intCast(i));
        }
        return out.items;
    }

    /// The current name of milestone `id`, null when the options don't
    /// name it.
    pub fn milestoneNameOf(p: *const Projection, id: []const u8) ?[]const u8 {
        for (p.options.milestones orelse return null) |m| {
            if (std.mem.eql(u8, m.id, id)) return if (m.name.len > 0) m.name else null;
        }
        return null;
    }

    /// The name of issue `i`'s effective milestone, an inherited one
    /// included: the milestone's current name, not the copy an issue
    /// keeps in `Milestone`, which may be older (a rename before 0.8.0, or
    /// by an older client). That copy only where there is no link, or the
    /// link doesn't resolve.
    pub fn milestoneName(p: *const Projection, i: u32) ?[]const u8 {
        if (p.milestone[i]) |id| if (p.milestoneNameOf(id)) |name| return name;
        return p.issues[i].milestone;
    }

    /// The name of the milestone issue `i` links itself
    /// (`X-Milestone-Id`), not an inherited one: its current name, else the
    /// `Milestone` text as written.
    pub fn ownMilestoneName(p: *const Projection, i: u32) ?[]const u8 {
        if (p.issues[i].milestone_id) |id| if (p.milestoneNameOf(id)) |name| return name;
        return p.issues[i].milestone;
    }

    /// Whether issue `i`'s effective milestone comes from a parent.
    pub fn milestoneInherited(p: *const Projection, i: u32) bool {
        const eff = p.milestone[i] orelse return false;
        const own = p.issues[i].milestone_id orelse return true;
        return !std.mem.eql(u8, own, eff);
    }

    pub fn problemsOf(p: *const Projection, i: u32) []const Problem {
        return p.problems_of[i];
    }
};

pub fn build(arena: Allocator, issues: []const Issue, options: Options) Allocator.Error!Projection {
    const n: u32 = @intCast(issues.len);
    const done = struct {
        fn f(o: Options, issue: Issue) bool {
            return issue.state.isDone(o.done_states);
        }
    }.f;
    const active = struct {
        fn f(o: Options, issue: Issue) bool {
            return !done(o, issue) and !issue.deleted;
        }
    }.f;
    var index: std.StringHashMapUnmanaged(u32) = .empty;
    for (issues, 0..) |issue, i| try index.put(arena, issue.id, @intCast(i));
    var problems: std.ArrayList(Problem) = .empty;

    // A missing event target may be a comment of another issue.
    var comment_owner: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (issues) |issue| for (issue.comments) |c| {
        try comment_owner.put(arena, try c.oid.hexAlloc(arena), issue.id);
    };
    for (issues) |issue| for (issue.event_problems) |ep| switch (ep.kind) {
        .invalid => try problems.append(arena, .{ .id = issue.id, .kind = .invalid_event }),
        .dangling => if (comment_owner.get(ep.target.?)) |owner|
            try problems.append(arena, .{
                .id = issue.id,
                .kind = .event_in_other_issue,
                .other = owner,
            })
        else
            try problems.append(arena, .{ .id = issue.id, .kind = .pending_event }),
    };

    for (issues) |issue| for (issue.invalid_fields) |f| try problems.append(arena, .{
        .id = issue.id,
        .kind = .invalid_value,
        .key = f.key,
        .value = f.value,
    });
    try duplicateForgeIds(arena, issues, &problems);

    // Parents as written, minus missing targets and self-references.
    const parent = try arena.alloc(u32, n);
    for (issues, parent) |issue, *p| {
        p.* = none;
        const target = issue.parent orelse continue;
        if (std.mem.eql(u8, target, issue.id)) {
            try problems.append(arena, .{ .id = issue.id, .kind = .parent_self });
        } else if (index.get(target)) |t| {
            if (issues[t].kind != .patch) p.* = t else try problems.append(arena, .{
                .id = issue.id,
                .kind = .parent_is_patch,
                .other = target,
            });
        } else try problems.append(arena, .{
            .id = issue.id,
            .kind = .parent_missing,
            .other = target,
        });
    }

    // Follow each chain once. Report every member of a cycle, cut it at
    // its smallest ID.
    const colour = try arena.alloc(u8, n); // 0 unvisited, 1 on the current path, 2 done
    @memset(colour, 0);
    var path: std.ArrayList(u32) = .empty;
    for (0..n) |start_usize| {
        const start: u32 = @intCast(start_usize);
        if (colour[start] != 0) continue;
        path.clearRetainingCapacity();
        var cur = start;
        while (cur != none and colour[cur] == 0) {
            colour[cur] = 1;
            try path.append(arena, cur);
            cur = parent[cur];
        }
        if (cur != none and colour[cur] == 1) {
            // cur to the end of path is a cycle.
            const at = std.mem.findScalar(u32, path.items, cur).?;
            const cycle = path.items[at..];
            var cut = cycle[0];
            for (cycle) |c| if (std.mem.lessThan(u8, issues[c].id, issues[cut].id)) {
                cut = c;
            };
            for (cycle) |c| try problems.append(arena, .{
                .id = issues[c].id,
                .kind = .parent_cycle,
                .other = issues[parent[c]].id,
            });
            parent[cut] = none;
        }
        for (path.items) |p| colour[p] = 2;
    }

    // Children (by creation time, then ID) and depths.
    var kids = try arena.alloc(std.ArrayList(u32), n);
    for (kids) |*k| k.* = .empty;
    var roots: std.ArrayList(u32) = .empty;
    for (parent, 0..) |p, i| {
        const idx: u32 = @intCast(i);
        if (p == none) try roots.append(arena, idx) else try kids[p].append(arena, idx);
    }
    const Order = struct {
        issues: []const Issue,
        fn lt(o: @This(), a: u32, b: u32) bool {
            const x = o.issues[a];
            const y = o.issues[b];
            if (x.created != y.created) return x.created < y.created;
            return std.mem.lessThan(u8, x.id, y.id);
        }
    };
    stableSort(u32, roots.items, Order{ .issues = issues }, Order.lt);
    const children = try arena.alloc([]const u32, n);
    for (kids, children) |*k, *c| {
        stableSort(u32, k.items, Order{ .issues = issues }, Order.lt);
        c.* = k.items;
    }
    const depth = try arena.alloc(u32, n);
    var stack: std.ArrayList(u32) = .empty;
    for (roots.items) |r| {
        depth[r] = 0;
        try stack.append(arena, r);
    }
    var reached: usize = 0;
    while (stack.pop()) |i| {
        reached += 1;
        if (depth[i] > options.max_depth) try problems.append(
            arena,
            .{ .id = issues[i].id, .kind = .too_deep },
        );
        for (children[i]) |c| {
            depth[c] = depth[i] + 1;
            try stack.append(arena, c);
        }
    }
    std.debug.assert(reached == n); // cycles were cut: a forest

    const blockers = try arena.alloc([]const u32, n);
    var blocks_lists = try arena.alloc(std.ArrayList(u32), n);
    for (blocks_lists) |*b| b.* = .empty;
    for (issues, blockers, 0..) |issue, *bl, i| {
        var list: std.ArrayList(u32) = .empty;
        for (issue.blocked_by) |target| {
            if (std.mem.eql(u8, target, issue.id)) {
                try problems.append(arena, .{ .id = issue.id, .kind = .blocker_self });
            } else if (index.get(target)) |t| {
                try list.append(arena, t);
                try blocks_lists[t].append(arena, @intCast(i));
            } else try problems.append(arena, .{
                .id = issue.id,
                .kind = .blocker_missing,
                .other = target,
            });
        }
        bl.* = list.items;
    }
    const blocks = try arena.alloc([]const u32, n);
    for (blocks_lists, blocks) |*l, *b| b.* = l.items;

    // Over the effective forest, which has no cycles.
    const open_below = try arena.alloc(bool, n);
    const leaves = try arena.alloc(Progress, n);
    var post: std.ArrayList(u32) = .empty;
    try stack.appendSlice(arena, roots.items);
    while (stack.pop()) |i| {
        try post.append(arena, i);
        try stack.appendSlice(arena, children[i]);
    }
    var k = post.items.len;
    while (k > 0) { // children before parents
        k -= 1;
        const i = post.items[k];
        open_below[i] = false;
        leaves[i] = .{ .closed = 0, .total = 0 };
        for (children[i]) |c| {
            if (open_below[c] or active(options, issues[c])) open_below[i] = true;
            // A child with leaves below passes them through, deleted or
            // not. Otherwise it is a leaf, unless deleted.
            const add: Progress = if (leaves[c].total > 0)
                leaves[c]
            else if (issues[c].deleted)
                .{ .closed = 0, .total = 0 }
            else
                .{ .closed = @intFromBool(done(options, issues[c])), .total = 1 };
            leaves[i].closed +|= add.closed;
            leaves[i].total +|= add.total;
        }
        if (leaves[i].total > options.max_progress_leaves) try problems.append(
            arena,
            .{ .id = issues[i].id, .kind = .too_many_leaves },
        );
        if (done(options, issues[i]) and !issues[i].deleted and open_below[i]) try problems.append(
            arena,
            .{ .id = issues[i].id, .kind = .closed_with_open_descendants },
        );
    }
    for (post.items) |i| { // parents before children
        if (!active(options, issues[i])) continue;
        if (parent[i] != none and issues[parent[i]].deleted) try problems.append(arena, .{
            .id = issues[i].id,
            .kind = .parent_deleted,
            .other = issues[parent[i]].id,
        });
        var up = parent[i];
        while (up != none) : (up = parent[up]) {
            if (issues[up].deleted) continue; // the rule passes through
            if (done(options, issues[up])) {
                try problems.append(arena, .{
                    .id = issues[i].id,
                    .kind = .open_under_closed_ancestor,
                    .other = issues[up].id,
                });
                break;
            }
        }
    }
    try blockerCycles(arena, issues, blockers, &problems);

    // Parents first. `pass` is what an inheriting child gets: a deleted
    // node passes its parent's through. Inheriting has no depth limit, as
    // in the guards.
    const eff = try arena.alloc(?[]const u8, n);
    const pass = try arena.alloc(?[]const u8, n);
    var statuses: std.StringHashMapUnmanaged(fields_fmt.MilestoneStatus) = .empty;
    for (options.milestones orelse &.{}) |m| try statuses.put(arena, m.id, m.status);
    for (post.items) |i| {
        const issue = issues[i];
        const ext = issue.extensions();
        const up: ?[]const u8 = if (parent[i] == none) null else pass[parent[i]];
        const has_id = ext.milestone_id != null;
        const has_parent = parent[i] != none;
        eff[i] = switch (fields_fmt.MilestoneMode.of(ext.milestone_mode, .{
            .has_id = has_id,
            .has_parent = has_parent,
        })) {
            .none => null,
            .inherit => up,
            .explicit => blk: {
                const id = ext.milestone_id orelse break :blk null;
                if (options.milestones == null) break :blk id;
                const status = statuses.get(id) orelse {
                    if (!issue.deleted) try problems.append(
                        arena,
                        .{ .id = issue.id, .kind = .milestone_missing, .other = id },
                    );
                    break :blk null;
                };
                if (status == .retired) {
                    if (!issue.deleted) try problems.append(
                        arena,
                        .{ .id = issue.id, .kind = .milestone_retired, .other = id },
                    );
                    break :blk null;
                }
                break :blk id;
            },
        };
        pass[i] = if (issue.deleted) up else eff[i];
        // A patch is no work of a milestone's.
        const counts = active(options, issue) and issue.kind != .patch;
        if (counts) if (eff[i]) |m| if (statuses.get(m)) |status| {
            if (status == .completed) try problems.append(arena, .{
                .id = issue.id,
                .kind = .open_in_completed_milestone,
                .other = m,
            });
        };
    }

    var per_issue = try arena.alloc(std.ArrayList(Problem), n);
    for (per_issue) |*l| l.* = .empty;
    for (problems.items) |pr| try per_issue[index.get(pr.id).?].append(arena, pr);
    const problems_of = try arena.alloc([]const Problem, n);
    for (per_issue, problems_of) |l, *o| o.* = l.items;

    return .{
        .issues = issues,
        .problems_of = problems_of,
        .milestone = eff,
        .parent = parent,
        .children = children,
        .blockers = blockers,
        .blocks = blocks,
        .depth = depth,
        .problems = problems.items,
        .roots = roots.items,
        .options = options,
        .index = index,
        .leaves = leaves,
    };
}

/// Issues whose live `Provider-ID`s (`forge_ids.liveNumber`: per
/// repository, the one added last) name one forge issue: each is reported
/// with another of them. Deleted issues are left out.
fn duplicateForgeIds(
    arena: Allocator,
    issues: []const Issue,
    problems: *std.ArrayList(Problem),
) Allocator.Error!void {
    const Claim = struct { issue: u32, provider_id: []const u8 };
    var claims: std.StringArrayHashMapUnmanaged(std.ArrayList(Claim)) = .empty;
    var repos: std.ArrayList([]const u8) = .empty;
    for (issues, 0..) |issue, i| {
        if (issue.deleted) continue;
        repos.clearRetainingCapacity();
        var k = issue.provider_ids.len;
        each: while (k > 0) {
            k -= 1;
            const pid = issue.provider_ids[k];
            const r = ic.Repository.fromProviderId(pid) orelse continue;
            const n = r.numberOf(pid) orelse continue;
            const repo = try forgeKey(arena, r);
            for (repos.items) |seen| if (std.mem.eql(u8, seen, repo)) continue :each;
            try repos.append(arena, repo);
            const key = try std.fmt.allocPrint(arena, "{s}#{d}", .{ repo, n });
            const gop = try claims.getOrPut(arena, key);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, .{ .issue = @intCast(i), .provider_id = pid });
        }
    }
    for (claims.values()) |list| {
        if (list.items.len < 2) continue;
        for (list.items, 0..) |c, j| {
            const other = list.items[if (j == 0) 1 else 0];
            try problems.append(arena, .{
                .id = issues[c.issue].id,
                .kind = .duplicate_forge_id,
                .other = issues[other.issue].id,
                .key = "Provider-ID",
                .value = c.provider_id,
            });
        }
    }
}

/// One text per forge repository, however its IDs spell it: the host in
/// lower case, GitHub's owner and name too (github.com ignores their case).
fn forgeKey(arena: Allocator, r: ic.Repository) Allocator.Error![]const u8 {
    const canonical = try r.canonical(arena);
    if (r.forge != .github) return canonical;
    return std.ascii.allocLowerString(arena, canonical);
}

/// Tarjan's strongly connected components, iterative. A component with
/// more than one issue is a cycle.
fn blockerCycles(
    arena: Allocator,
    issues: []const Issue,
    edges: []const []const u32,
    problems: *std.ArrayList(Problem),
) Allocator.Error!void {
    const n = edges.len;
    const undef: u32 = none;
    const idx = try arena.alloc(u32, n);
    const low = try arena.alloc(u32, n);
    const on_stack = try arena.alloc(bool, n);
    @memset(idx, undef);
    @memset(on_stack, false);
    var counter: u32 = 0;
    var scc: std.ArrayList(u32) = .empty;
    const Frame = struct { v: u32, next: usize };
    var calls: std.ArrayList(Frame) = .empty;
    for (0..n) |s| {
        if (idx[s] != undef) continue;
        try calls.append(arena, .{ .v = @intCast(s), .next = 0 });
        idx[s] = counter;
        low[s] = counter;
        counter += 1;
        try scc.append(arena, @intCast(s));
        on_stack[s] = true;
        while (calls.items.len > 0) {
            const top = &calls.items[calls.items.len - 1];
            const v = top.v;
            if (top.next < edges[v].len) {
                const w = edges[v][top.next];
                top.next += 1;
                if (idx[w] == undef) {
                    idx[w] = counter;
                    low[w] = counter;
                    counter += 1;
                    try scc.append(arena, w);
                    on_stack[w] = true;
                    try calls.append(arena, .{ .v = w, .next = 0 });
                } else if (on_stack[w]) low[v] = @min(low[v], idx[w]);
                continue;
            }
            _ = calls.pop();
            if (calls.items.len > 0) {
                const u = calls.items[calls.items.len - 1].v;
                low[u] = @min(low[u], low[v]);
            }
            if (low[v] != idx[v]) continue;
            // v is the root of a component.
            const start = std.mem.findScalarLast(u32, scc.items, v).?;
            const comp = scc.items[start..];
            if (comp.len > 1) for (comp) |c| try problems.append(arena, .{
                .id = issues[c].id,
                .kind = .blocker_cycle,
            });
            for (comp) |c| on_stack[c] = false;
            scc.shrinkRetainingCapacity(start);
        }
    }
}

const testing = std.testing;

fn fakeIssue(id: []const u8, created: i64, state: []const u8, ext: issue_model.Extensions) Issue {
    var issue: Issue = .{
        .id = id,
        .tip = undefined,
        .root = undefined,
        .roots = 1,
        .title = id,
        .title_override = null,
        .description = "",
        .state = .parse(state),
        .labels = &.{},
        .fields = &.{},
        .conflicts = &.{},
        .author = undefined,
        .created = created,
        .updated = created,
        .comments = &.{},
        .format_version = "1",
        .commit_count = 1,
        .log = &.{},
    };
    issue.setExtensions(ext);
    return issue;
}

test "hierarchy, blocking, progress and workflow" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const issues = [_]Issue{
        fakeIssue("a-epic", 1, "open", .{}),
        fakeIssue("b-task", 2, "closed", .{ .parent = "a-epic" }),
        fakeIssue("c-task", 3, "open", .{ .parent = "a-epic", .blocked_by = &.{"d-blocker"} }),
        fakeIssue("d-blocker", 4, "open", .{ .workflow = "review" }),
        fakeIssue("e-sub", 5, "closed", .{ .parent = "c-task" }),
    };
    const p = try build(arena, &issues, .{});
    try testing.expectEqual(@as(usize, 0), p.problems.len);
    try testing.expectEqual(@as(usize, 2), p.roots.len);
    const epic = p.find("a-epic").?;
    try testing.expectEqual(@as(usize, 2), p.children[epic].len);
    // The epic's leaves are b and e, both closed. c isn't a leaf.
    try testing.expectEqual(Progress{ .closed = 2, .total = 2 }, p.progress(epic).?);
    try testing.expect(p.activelyBlocked(p.find("c-task").?));
    try testing.expectEqual(@as(usize, 1), p.blocks[p.find("d-blocker").?].len);
    try testing.expectEqualStrings("backlog", p.workflow(epic).?);
    try testing.expectEqualStrings("review", p.workflow(p.find("d-blocker").?).?);
    try testing.expect(p.workflow(p.find("b-task").?) == null);
    try testing.expectEqual(@as(u32, 2), p.depth[p.find("e-sub").?]);

    // The default done states: a `wontfix` blocker no longer blocks, and a
    // `duplicate` leaf counts as done.
    var more = issues;
    more[3].state = .{ .other = "wontfix" };
    more[1].state = .{ .other = "duplicate" };
    const q = try build(arena, &more, .{});
    try testing.expect(!q.activelyBlocked(q.find("c-task").?));
    try testing.expectEqual(Progress{ .closed = 2, .total = 2 }, q.progress(epic).?);
    // Done: none, though it keeps the one it was closed in.
    try testing.expect(q.workflow(q.find("d-blocker").?) == null);
    try testing.expectEqualStrings("review", q.issues[q.find("d-blocker").?].workflow.?);

    // Other states are open work, and the done states are configurable.
    more[1].state = .{ .other = "in-review" };
    const r = try build(arena, &more, .{});
    try testing.expectEqual(Progress{ .closed = 1, .total = 2 }, r.progress(epic).?);
    const s = try build(arena, &more, .{ .done_states = &.{"in-review"} });
    try testing.expectEqual(Progress{ .closed = 2, .total = 2 }, s.progress(epic).?);
    try testing.expect(s.activelyBlocked(s.find("c-task").?)); // wontfix isn't done here
}

test "broken graphs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const issues = [_]Issue{
        fakeIssue("x", 1, "open", .{ .parent = "y", .blocked_by = &.{"y"} }),
        fakeIssue("y", 2, "open", .{ .parent = "z", .blocked_by = &.{"x"} }),
        fakeIssue("z", 3, "open", .{ .parent = "x" }),
        fakeIssue("s", 4, "open", .{ .parent = "s", .blocked_by = &.{ "s", "gone" } }),
        fakeIssue("o", 5, "open", .{ .parent = "missing" }),
    };
    const p = try build(arena, &issues, .{});
    var counts = std.EnumArray(Problem.Kind, usize).initFill(0);
    for (p.problems) |pr| counts.getPtr(pr.kind).* += 1;
    try testing.expectEqual(@as(usize, 3), counts.get(.parent_cycle));
    try testing.expectEqual(@as(usize, 2), counts.get(.blocker_cycle));
    try testing.expectEqual(@as(usize, 1), counts.get(.parent_self));
    try testing.expectEqual(@as(usize, 1), counts.get(.blocker_self));
    try testing.expectEqual(@as(usize, 1), counts.get(.blocker_missing));
    try testing.expectEqual(@as(usize, 1), counts.get(.parent_missing));
    // x has the smallest ID on the cycle, so it becomes a root.
    try testing.expectEqual(none, p.parent[p.find("x").?]);

    // A chain of 12: everything deeper than 8 is reported.
    var chain: [12]Issue = undefined;
    var ids: [12][]const u8 = undefined;
    for (&ids, 0..) |*id, i| id.* = try std.fmt.allocPrint(arena, "n{d:0>2}", .{i});
    for (&chain, 0..) |*c, i| c.* = fakeIssue(ids[i], @intCast(i), "open", .{
        .parent = if (i == 0) null else ids[i - 1],
    });
    const deep = try build(arena, &chain, .{});
    var too_deep: usize = 0;
    for (deep.problems) |pr| if (pr.kind == .too_deep) {
        too_deep += 1;
    };
    try testing.expectEqual(@as(usize, 3), too_deep); // n09, n10, n11
}

test "random graphs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var prng: std.Random.DefaultPrng = .init(0x9e3779b97f4a7c15);
    const rand = prng.random();
    for (0..400) |_| {
        const n = rand.intRangeAtMost(usize, 1, 40);
        const ids = try arena.alloc([]const u8, n);
        for (ids, 0..) |*id, i| id.* = try std.fmt.allocPrint(arena, "i{d:0>3}", .{i});
        const issues = try arena.alloc(Issue, n);
        for (issues, 0..) |*is, i| {
            const parent: ?[]const u8 = switch (rand.uintLessThan(u8, 4)) {
                0 => null,
                1 => "missing",
                else => ids[rand.uintLessThan(usize, n)],
            };
            var bl: std.ArrayList([]const u8) = .empty;
            for (0..rand.uintAtMost(usize, 3)) |_| {
                try bl.append(arena, ids[rand.uintLessThan(usize, n)]);
            }
            const state = if (rand.boolean()) "open" else "closed";
            is.* = fakeIssue(ids[i], rand.intRangeAtMost(i64, 0, 5), state, .{
                .parent = parent,
                .blocked_by = bl.items,
            });
        }
        const a = try build(arena, issues, .{ .max_depth = 3 });
        const b = try build(arena, issues, .{ .max_depth = 3 });
        // Every issue reachable exactly once.
        var seen = try std.bit_set.Dynamic.initEmpty(arena, n);
        var stack: std.ArrayList(u32) = .empty;
        try stack.appendSlice(arena, a.roots);
        while (stack.pop()) |i| {
            try testing.expect(!seen.isSet(i));
            seen.set(i);
            try stack.appendSlice(arena, a.children[i]);
            if (a.parent[i] != none) {
                const siblings = a.children[a.parent[i]];
                try testing.expect(std.mem.findScalar(u32, siblings, i) != null);
            }
        }
        try testing.expectEqual(n, seen.count());
        try testing.expectEqualSlices(u32, a.parent, b.parent);
        try testing.expectEqual(a.problems.len, b.problems.len);
        for (0..n) |i| {
            // Against a plain walk of the subtree.
            var want: Progress = .{ .closed = 0, .total = 0 };
            var walk: std.ArrayList(u32) = .empty;
            try walk.appendSlice(arena, a.children[i]);
            while (walk.pop()) |c| {
                if (a.leaves[c].total > 0) {
                    try walk.appendSlice(arena, a.children[c]);
                } else if (!a.issues[c].deleted) {
                    want.total += 1;
                    if (a.isDone(c)) want.closed += 1;
                }
            }
            try testing.expectEqual(want, a.leaves[i]);
        }
    }
}

test "deleted issues" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var issues = [_]Issue{
        fakeIssue("a", 1, "closed", .{}),
        fakeIssue("b-gone", 2, "open", .{ .parent = "a" }), // deleted interior node
        fakeIssue("c", 3, "closed", .{ .parent = "b-gone" }),
        fakeIssue("d-gone", 4, "open", .{ .parent = "a" }), // deleted leaf
        fakeIssue("e", 5, "open", .{ .blocked_by = &.{"d-gone"} }),
    };
    issues[1].deleted = true;
    issues[3].deleted = true;
    const p = try build(arena, &issues, .{});
    // Only c counts: b passes through and d is a deleted leaf.
    try testing.expectEqual(Progress{ .closed = 1, .total = 1 }, p.progress(0).?);
    // a is closed with open but deleted descendants: fine. c is closed under
    // a deleted parent: only active issues are reported.
    try testing.expectEqual(@as(usize, 0), p.problems.len);
    try testing.expect(!p.activelyBlocked(p.find("e").?));
    try testing.expect(p.workflow(1) == null);

    // A live issue whose children are all deleted is a leaf again.
    var flat = issues;
    flat[1].deleted = false;
    flat[2].deleted = true;
    flat[1].state = .closed;
    const f = try build(arena, &flat, .{});
    try testing.expectEqual(Progress{ .closed = 1, .total = 1 }, f.progress(0).?);
    try testing.expect(f.progress(1) == null);

    // Reopening c under the deleted b is allowed, and reported.
    issues[2].state = .open;
    const q = try build(arena, &issues, .{});
    var kinds: std.ArrayList(Problem.Kind) = .empty;
    for (q.problems) |pr| try kinds.append(arena, pr.kind);
    try testing.expect(std.mem.findScalar(Problem.Kind, kinds.items, .parent_deleted) != null);
    const has = std.mem.findScalar(Problem.Kind, kinds.items, .open_under_closed_ancestor);
    try testing.expect(has != null);
}

test "duplicate forge IDs: live ones of issues not deleted" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var issues = [_]Issue{
        fakeIssue("a", 1, "open", .{}),
        fakeIssue("b", 2, "open", .{}),
        fakeIssue("c", 3, "open", .{}),
        fakeIssue("d", 4, "open", .{}),
        fakeIssue("e", 5, "open", .{}),
    };
    issues[0].provider_ids = &.{"github:acme/app#40"};
    // Another spelling of the same: GitHub ignores case.
    issues[1].provider_ids = &.{ "forgejo:acme/app#40", "github:Acme/App#40" };
    // #40 superseded by #55: no longer its number.
    issues[2].provider_ids = &.{ "github:acme/app#40", "github:acme/app#55" };
    issues[3].provider_ids = &.{"github:acme/app#40"};
    issues[3].deleted = true;
    // Another instance's #40.
    issues[4].provider_ids = &.{"forgejo:git.example.com/acme/app#40"};
    const p = try build(arena, &issues, .{});
    var found: usize = 0;
    for (p.problems) |pr| if (pr.kind == .duplicate_forge_id) {
        found += 1;
        try testing.expect(std.mem.eql(u8, pr.id, "a") or std.mem.eql(u8, pr.id, "b"));
    };
    try testing.expectEqual(@as(usize, 2), found);
    const of_a = p.problemsOf(p.find("a").?);
    try testing.expectEqualStrings("b", of_a[0].other.?);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "github:acme/app#40 is also issue b's forge ID",
        try std.fmt.bufPrint(&buf, "{f}", .{of_a[0]}),
    );
}

test "effective milestones" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var issues = [_]Issue{
        fakeIssue("root", 1, "open", .{ .milestone_id = "m1" }),
        fakeIssue("kid", 2, "open", .{ .parent = "root" }), // inherits m1
        fakeIssue("gone", 3, "open", .{ .parent = "root", .milestone_id = "m2" }),
        fakeIssue("grandkid", 4, "closed", .{ .parent = "gone" }), // m1 through gone
        fakeIssue("out", 5, "open", .{ .parent = "root", .milestone_mode = .none }),
        fakeIssue("lost", 6, "open", .{ .milestone_id = "m9" }),
        fakeIssue("late", 7, "open", .{ .milestone_id = "m2" }),
    };
    issues[2].deleted = true;
    const p = try build(arena, &issues, .{ .milestones = &.{
        .{ .id = "m1", .status = .open },
        .{ .id = "m2", .status = .completed },
    } });
    const eff = struct {
        fn f(q: Projection, id: []const u8) ?[]const u8 {
            return q.milestone[q.find(id).?];
        }
    }.f;
    try testing.expectEqualStrings("m1", eff(p, "kid").?);
    try testing.expectEqualStrings("m1", eff(p, "grandkid").?);
    try testing.expect(eff(p, "out") == null);
    try testing.expect(eff(p, "lost") == null);
    // m1's leaves: kid and grandkid. root has live children, gone is deleted.
    try testing.expectEqual(@as(usize, 2), (try p.milestoneLeaves(arena, "m1")).len);
    const progress = try p.milestoneProgress(arena, "m1");
    try testing.expectEqual(@as(u32, 1), progress.closed); // grandkid
    try testing.expectEqual(@as(u32, 2), progress.total);
    // root, kid and grandkid; gone is deleted, out has none.
    const members = try p.milestoneIssues(arena, "m1");
    try testing.expectEqual(@as(usize, 3), members.len);
    for (members) |i| try testing.expect(!p.issues[i].deleted);
    var kinds: std.ArrayList(Problem.Kind) = .empty;
    for (p.problems) |pr| try kinds.append(arena, pr.kind);
    try testing.expectEqualSlices(
        Problem.Kind,
        &.{ .open_in_completed_milestone, .milestone_missing }, // late, lost (post-order)
        kinds.items,
    );

    // Without the catalog, links are taken as they are and nothing is
    // reported about them.
    const bare = try build(arena, &issues, .{});
    try testing.expectEqualStrings("m9", eff(bare, "lost").?);
    try testing.expectEqualStrings("m1", eff(bare, "kid").?);
    try testing.expectEqual(@as(usize, 0), bare.problems.len);
}

test "patches: no parent, no progress, but blockers; what stands in a merge's way" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const oid = @import("../backend/object.zig").Oid.parseHex;
    const head = try oid(.sha1, "1111111111111111111111111111111111111111");
    const old = try oid(.sha1, "2222222222222222222222222222222222222222");
    const by = struct {
        fn f(email: []const u8) @import("../backend/object.zig").Signature {
            return .{ .name = "N", .email = email, .time = 1, .tz_offset_minutes = 0 };
        }
    }.f;
    var patch = fakeIssue("p-patch", 5, "open", .{
        .milestone_id = "m1",
        .blocked_by = &.{ "a-task", "c-done" },
    });
    patch.kind = .patch;
    patch.patch = .{
        .author = by("me@e.x"),
        .draft = true,
        .revisions = &.{
            .{ .head = old, .base = old, .recorded_in = old, .author = by("me@e.x") },
            .{ .head = head, .base = old, .recorded_in = old, .author = by("me@e.x") },
        },
        .current = 1,
        .standing = &.{
            .{ .commit = old, .author = by("a@e.x"), .verdict = .approve, .revision = head },
            .{ .commit = old, .author = by("b@e.x"), .verdict = .approve, .revision = old },
            .{ .commit = old, .author = by("c@e.x"), .verdict = .request_changes, .revision = old },
            .{ .commit = old, .author = by("me@e.x"), .verdict = .approve, .revision = head },
        },
    };
    const issues = [_]Issue{
        fakeIssue("a-task", 1, "open", .{ .milestone_id = "m1" }),
        fakeIssue("b-sub", 2, "open", .{ .parent = "p-patch" }),
        fakeIssue("c-done", 3, "closed", .{ .milestone_id = "m1" }),
        patch,
    };
    const p = try build(arena, &issues, .{
        .milestones = &.{.{ .id = "m1", .status = .completed }},
    });
    const i = p.find("p-patch").?;
    // The sub-issue is a root, and says why.
    try testing.expectEqual(@as(usize, 4), p.roots.len);
    try testing.expectEqual(Problem.Kind.parent_is_patch, p.problemsOf(1)[0].kind);
    try testing.expect(p.progress(i) == null and p.workflow(i) == null);
    // It is in the milestone, but isn't its work: no problem, no count.
    try testing.expectEqualStrings("m1", p.milestone[i].?);
    try testing.expectEqual(@as(usize, 0), p.problemsOf(i).len);
    try testing.expectEqual(Progress{ .closed = 1, .total = 2 }, try p.milestoneProgress(
        arena,
        "m1",
    ));
    try testing.expectEqual(@as(usize, 2), (try p.milestoneIssues(arena, "m1")).len);

    try testing.expect(p.activelyBlocked(i));
    const why = try p.patchObstacles(arena, i, .{ .required_approvals = 2 });
    try testing.expectEqual(@as(usize, 4), why.len);
    try testing.expect(why[0] == .draft);
    try testing.expectEqualStrings("c@e.x", why[1].changes_requested.author.email);
    try testing.expectEqual(@as(u32, 1), why[2].approvals.have);
    try testing.expectEqualStrings("a-task", why[3].blocked_by);
    try testing.expectEqual(@as(usize, 3), (try p.patchObstacles(arena, i, .{})).len);
    try testing.expectEqual(@as(usize, 0), (try p.patchObstacles(arena, 0, .{})).len);
}
