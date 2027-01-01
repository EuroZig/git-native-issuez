//! The milestone catalog: `refs/milestones/<uuid>`, written and merged by
//! the same engine as issues.
//!
//!     Create milestone v1.0
//!
//!     <optional description>
//!
//!     Name: v1.0
//!     X-Due-Date: 2026-12-01
//!     X-Milestone-Status: open        # open, completed or retired
//!     X-Blocked-By: <uuid>, <uuid>    # milestones reached first
//!     Format-Version: 1
//!
//! A rename writes a new `Name:`. UUIDs are never reused.

const std = @import("std");
const stableSort = @import("../sort.zig").stable;
const Allocator = std.mem.Allocator;
const object = @import("../backend/object.zig");
const RefUpdate = @import("../backend/contract.zig").RefUpdate;
const trailers = @import("../format/trailers.zig");
const fields_fmt = @import("../format/fields.zig");
const uuid_fmt = @import("../format/uuid.zig");
const repo_mod = @import("repo.zig");
const projection_mod = @import("projection.zig");
const issue_model = @import("../model/issue.zig");
const Issue = issue_model.Issue;

const Oid = object.Oid;

pub const ref_prefix = repo_mod.milestone_ref_prefix;

pub const Milestone = struct {
    id: []const u8,
    tip: Oid,
    name: []const u8,
    description: []const u8,
    due: ?fields_fmt.Date,
    /// `open` when missing or unknown.
    status: fields_fmt.MilestoneStatus,
    created: i64,
    /// The tip's author time.
    updated: i64 = 0,
    /// Who created it, with their host UUID if the commit has one.
    author: object.Signature = .{ .name = "", .email = "", .time = 0, .tz_offset_minutes = 0 },
    author_id: ?[]const u8 = null,
    /// When the status it has was set, by the commit that set it last;
    /// null when no commit after the root changed it.
    status_changed: ?i64 = null,
    /// `X-Blocked-By`: the milestones to reach first, full UUIDs.
    blocked_by: []const []const u8 = &.{},
    /// One of them is open (`list` and `find` set it).
    blocked: bool = false,
    conflicts: []const @import("../model/issue.zig").Conflict,
};

/// The author time of the last commit after the root that set the status.
fn statusChanged(m: Issue) ?i64 {
    var at: ?i64 = null;
    for (m.comments) |c| for (c.changes) |ch| {
        if (std.ascii.eqlIgnoreCase(ch.key, "X-Milestone-Status")) at = c.author.time;
    };
    return at;
}

pub fn Catalog(comptime B: type) type {
    const R = repo_mod.Repo(B);
    return struct {
        const Self = @This();

        repo: R,

        pub const Error = R.Error;

        pub fn init(backend: *B) Self {
            return .{ .repo = R.init(backend) };
        }

        /// With the repo's limits and settings, as the other parts'
        /// `fromRepo`.
        pub fn fromRepo(repo: R) Self {
            return .{ .repo = repo };
        }

        fn b(self: Self) *B {
            return self.repo.backend;
        }

        pub fn refs(self: Self, arena: Allocator) Error![]const repo_mod.IssueRef {
            const entries = try self.b().listRefs(arena, ref_prefix);
            const out = try arena.alloc(repo_mod.IssueRef, entries.len);
            for (entries, out) |e, *r| r.* = .{ .name = e.name, .tip = e.oid };
            return out;
        }

        pub fn load(self: Self, arena: Allocator, ref: repo_mod.IssueRef) Error!Milestone {
            const m = try self.repo.load(arena, ref);
            const header = repo_mod.milestoneHeader(m);
            return .{
                .id = ref.id(),
                .tip = ref.tip,
                .name = header.name,
                .description = m.description,
                .due = m.due_date,
                .status = header.status,
                .created = m.created,
                .updated = m.updated,
                .author = m.author,
                .author_id = m.author_id,
                .status_changed = statusChanged(m),
                .blocked_by = m.blocked_by,
                .conflicts = m.conflicts,
            };
        }

        /// By due date (none last), then name, and each after the
        /// milestones that block it (`orderByBlockers`). Milestones whose
        /// history can't be read are left out; `git issue fsck` reports
        /// them.
        pub fn list(self: Self, arena: Allocator) Error![]Milestone {
            var loaded: std.ArrayList(Milestone) = .empty;
            for (try self.refs(arena)) |r| {
                try loaded.append(arena, self.load(arena, r) catch |err| switch (err) {
                    error.CorruptIssue,
                    error.HistoryTooLong,
                    error.MissingParent,
                    error.NoRoot,
                    => continue,
                    else => |e| return e,
                });
            }
            const out = loaded.items;
            for (out) |*m| m.blocked = blockedIn(out, m.*);
            stableSort(Milestone, out, {}, struct {
                fn lt(_: void, x: Milestone, y: Milestone) bool {
                    if (x.due != null and y.due != null) {
                        const o = x.due.?.order(y.due.?);
                        if (o != .eq) return o == .lt;
                    } else if ((x.due == null) != (y.due == null)) return x.due != null;
                    return std.mem.lessThan(u8, x.name, y.name);
                }
            }.lt);
            return orderByBlockers(arena, out);
        }

        pub fn find(self: Self, arena: Allocator, id: []const u8) Error!?Milestone {
            if (!uuid_fmt.isCanonical(id)) return null;
            const name = try repo_mod.milestoneRefName(arena, id);
            const tip = (try self.b().resolveRef(name)) orelse return null;
            var m = try self.load(arena, .{ .name = name, .tip = tip });
            for (m.blocked_by) |blocker| {
                const ref = try repo_mod.milestoneRefName(arena, blocker);
                const at = (try self.b().resolveRef(ref)) orelse continue;
                const other = self.load(arena, .{ .name = ref, .tip = at }) catch continue;
                if (other.status == .open) m.blocked = true;
            }
            return m;
        }

        pub const Match = union(enum) {
            one: Milestone,
            /// Nothing matches, but a retired milestone has this name:
            /// name it by its ID.
            retired_name: Milestone,
            none,
            many: []const Milestone,
        };

        /// By ID prefix, else by exact name. Retired ones only match by ID;
        /// a retired one's name is `retired_name`.
        pub fn resolve(self: Self, arena: Allocator, key: []const u8) Error!Match {
            const all = try self.list(arena);
            return switch (try match(arena, all, key)) {
                .none => for (all) |m| {
                    if (std.mem.eql(u8, m.name, key)) break .{ .retired_name = m };
                } else .none,
                else => |found| found,
            };
        }

        /// By ID prefix, else by the name of one that isn't retired.
        fn match(arena: Allocator, all: []const Milestone, key: []const u8) Allocator.Error!Match {
            var hits: std.ArrayList(Milestone) = .empty;
            if (key.len >= 4) for (all) |m| {
                if (std.mem.startsWith(u8, m.id, key)) try hits.append(arena, m);
            };
            if (hits.items.len == 0) for (all) |m| {
                const named = m.status != .retired and std.mem.eql(u8, m.name, key);
                if (named) try hits.append(arena, m);
            };
            return switch (hits.items.len) {
                0 => .none,
                1 => .{ .one = hits.items[0] },
                else => .{ .many = hits.items },
            };
        }

        /// What an issue write asks for. Null leaves a part unchanged.
        pub const ChoiceSpec = struct {
            /// A milestone name, like `--milestone`: it links the one open
            /// milestone with exactly this name, else it is written as plain
            /// text (as upstream writes it). Empty clears the milestone, and
            /// stops inheriting one.
            name: ?[]const u8 = null,
            /// A catalog milestone by ID prefix or name, like `--milestone-id`.
            /// Doesn't go with `name`.
            id: ?[]const u8 = null,
            mode: ?fields_fmt.MilestoneMode = null,
            /// The issue being edited. Null on create.
            current: ?Issue = null,
            /// The same write sets a parent, so the issue may inherit.
            parent_given: bool = false,
        };

        /// What to write; `edit` is `CreateSpec`/`EditSpec`'s `milestone`.
        pub const Choice = struct {
            text: ?[]const u8 = null,
            id: ?[]const u8 = null,
            mode: ?fields_fmt.MilestoneMode = null,
            /// `name` matched no open milestone of a non-empty catalog and is
            /// kept as text only.
            text_only: bool = false,

            pub fn edit(c: Choice) ?repo_mod.MilestoneEdit {
                return .fromParts(.{ .text = c.text, .id = c.id, .mode = c.mode });
            }
        };

        pub const Refusal = union(enum) {
            /// `id` and `name` both given.
            id_with_name,
            /// `id` with mode `inherit` or `none`.
            id_with_mode: fields_fmt.MilestoneMode,
            /// Mode `explicit` with an empty name.
            explicit_needs_milestone,
            /// Mode `explicit` with neither a name nor an `id`, and the issue
            /// isn't linked to a catalog milestone yet.
            explicit_needs_id,
            /// `id` matches no milestone.
            no_such_milestone: []const u8,
            /// `id` names a retired milestone, which only matches by ID.
            retired_name: Milestone,
            ambiguous_id: []const Milestone,
            /// `name` belongs to a completed or retired milestone only.
            not_open: Milestone,
            /// Mode `explicit` with a `name` no open milestone has.
            no_open_named: []const u8,
            ambiguous_name: []const Milestone,
        };

        pub const Chosen = union(enum) { ok: Choice, refused: Refusal };

        /// Turns a milestone name, ID and mode into what to write. The same
        /// rules as `git issue create/edit --milestone`, `--milestone-id`,
        /// `--milestone-mode` and `--no-milestone`.
        pub fn choose(self: Self, arena: Allocator, spec: ChoiceSpec) Error!Chosen {
            var out: Choice = .{ .text = spec.name, .mode = spec.mode };
            if (spec.id) |key| {
                if (spec.name != null) return .{ .refused = .id_with_name };
                if (spec.mode) |m| if (m != .explicit) return .{
                    .refused = .{ .id_with_mode = m },
                };
                return switch (try self.resolve(arena, key)) {
                    .one => |m| .{ .ok = .{ .id = m.id } },
                    .retired_name => |m| .{ .refused = .{ .retired_name = m } },
                    .none => .{ .refused = .{ .no_such_milestone = key } },
                    .many => |ms| .{ .refused = .{ .ambiguous_id = ms } },
                };
            }
            const current_id = if (spec.current) |c| c.milestone_id != null else false;
            if (out.mode == .explicit) {
                if (out.text) |t| {
                    if (t.len == 0) return .{ .refused = .explicit_needs_milestone };
                } else if (!current_id) return .{ .refused = .explicit_needs_id };
            }
            const has_link = spec.parent_given or if (spec.current) |c|
                c.milestone_id != null or c.milestone_mode != null or c.parent != null
            else
                false;
            const name = out.text orelse return .{ .ok = out };
            if (name.len == 0) {
                if (out.mode == null and has_link) out.mode = .none;
                return .{ .ok = out };
            }
            // inherit/none with a name: keep the text, no catalog link.
            if (out.mode != null and out.mode.? != .explicit) return .{ .ok = out };
            const all = try self.list(arena);
            var hits: std.ArrayList(Milestone) = .empty;
            for (all) |m| if (m.status == .open and std.mem.eql(u8, m.name, name)) {
                try hits.append(arena, m);
            };
            switch (hits.items.len) {
                0 => {
                    for (all) |m| if (std.mem.eql(u8, m.name, name)) return .{
                        .refused = .{ .not_open = m },
                    };
                    if (out.mode == .explicit) return .{ .refused = .{ .no_open_named = name } };
                    out.text_only = all.len > 0;
                    // The text replaces a catalog link.
                    if (current_id) out.mode = .none;
                    return .{ .ok = out };
                },
                1 => return .{ .ok = .{ .id = hits.items[0].id } },
                else => return .{ .refused = .{ .ambiguous_name = hits.items } },
            }
        }

        pub const CreateSpec = struct {
            name: []const u8,
            description: []const u8 = "",
            due: ?fields_fmt.Date = null,
            author: ?repo_mod.Signature = null,
            /// Imports bring completed and retired ones.
            status: fields_fmt.MilestoneStatus = .open,
            /// `X-Blocked-By`: milestones that exist, full UUIDs.
            blocked_by: []const []const u8 = &.{},
            /// Skips the names rule (`nameTaken`): for a mirror bringing in
            /// a forge's milestone, where a second one with a name exists
            /// anyway (`git issue fsck` notes it).
            allow_taken_name: bool = false,
        };

        /// `id` is the full UUID.
        pub const Created = struct { id: []const u8, tip: Oid };

        /// `options` as for `Repo.update`.
        pub fn create(
            self_in: Self,
            arena: Allocator,
            spec: CreateSpec,
            options: repo_mod.WriteOptions,
        ) Error!Created {
            const self = self_in.withOptions(options);
            try checkName(spec.name);
            if (spec.status != .retired and !spec.allow_taken_name) {
                if (nameTaken(try self.list(arena), null, spec.name) != null)
                    return error.MilestoneNameTaken;
            }
            var tl: std.ArrayList(trailers.Trailer) = .empty;
            try tl.append(arena, .{ .key = "Name", .value = spec.name });
            if (spec.due) |d| {
                if (!d.isValid()) return error.InvalidValue;
                const text = try std.fmt.allocPrint(arena, "{f}", .{d});
                try tl.append(arena, .{ .key = "X-Due-Date", .value = text });
            }
            try tl.append(arena, .{ .key = "X-Milestone-Status", .value = @tagName(spec.status) });
            if (spec.blocked_by.len > 0) {
                const all = try self.list(arena);
                const set = try blockerSet(arena, all, null, &.{}, spec.blocked_by, &.{});
                const value = try std.mem.join(arena, ", ", set);
                try tl.append(arena, .{ .key = "X-Blocked-By", .value = value });
            }
            if (self.repo.call.author_id) |id| {
                if (!uuid_fmt.isCanonical(id)) return error.InvalidValue;
                try tl.append(arena, .{ .key = issue_model.author_id_key, .value = id });
            }
            try tl.append(arena, .{ .key = "Format-Version", .value = "1" });
            const subject = try std.fmt.allocPrint(arena, "Create milestone {s}", .{spec.name});
            const message = try trailers.build(arena, subject, spec.description, tl.items);
            const who = try self.repo.identity(arena, spec.author);
            const oid = try self.repo.writeCommit(arena, &.{}, who, message);
            var attempt: u8 = 0;
            while (attempt < self.repo.limits.cas_retries) : (attempt += 1) {
                var random: [16]u8 = undefined;
                self.b().randomBytes(&random);
                const id = uuid_fmt.Uuid.fromRandom(random);
                const name = try repo_mod.milestoneRefName(arena, id.slice());
                const created: Created = .{ .id = name[name.len - id.text.len ..], .tip = oid };
                if (self.repo.call.dry_run) return created;
                self.b().updateRefs(&.{.{ .name = name, .op = .{ .create = oid } }}) catch |err|
                    switch (err) {
                        error.RefConflict => continue,
                        else => |e| return e,
                    };
                if (self.repo.call.retries) |r| r.* = attempt;
                return created;
            }
            return error.ConcurrentModification;
        }

        pub const EditSpec = struct {
            name: ?[]const u8 = null,
            due: ?repo_mod.EditSpec.DateEdit = null,
            status: ?fields_fmt.MilestoneStatus = null,
            /// Replaces the description, with `X-Event: description-edit`.
            description: ?[]const u8 = null,
            /// Milestones to reach first, and ones that no longer block
            /// it, full UUIDs. Added ones must exist; none may be itself or
            /// close a loop.
            add_blocked_by: []const []const u8 = &.{},
            remove_blocked_by: []const []const u8 = &.{},
            /// The commit message. Defaults to "Complete milestone", ...
            message: ?[]const u8 = null,
            author: ?repo_mod.Signature = null,
            expect: ?Oid = null,
        };

        /// The catalog with `options` for its next write.
        fn withOptions(self: Self, options: repo_mod.WriteOptions) Self {
            var me = self;
            me.repo = self.repo.withOptions(options);
            return me;
        }

        /// One commit for all of it. `options` as for `Repo.update`.
        pub fn edit(
            self_in: Self,
            arena: Allocator,
            id: []const u8,
            spec: EditSpec,
            options: repo_mod.WriteOptions,
        ) Error!Oid {
            const self = self_in.withOptions(options);
            const limits = self.repo.limits;
            var tl: std.ArrayList(trailers.Trailer) = .empty;
            var what: std.ArrayList([]const u8) = .empty;
            var expect = spec.expect;
            var listed: ?[]Milestone = null;
            if (spec.add_blocked_by.len > 0 or spec.remove_blocked_by.len > 0) {
                // The new set from the milestone as read now; the write
                // expects that tip, so an edit in between isn't lost.
                const all = try self.list(arena);
                listed = all;
                const current = findIn(all, id) orelse return error.ReferenceNotFound;
                if (expect) |want| if (!want.eql(current.tip)) return error.VersionMismatch;
                expect = current.tip;
                const set = try blockerSet(
                    arena,
                    all,
                    id,
                    current.blocked_by,
                    spec.add_blocked_by,
                    spec.remove_blocked_by,
                );
                const value = try std.mem.join(arena, ", ", set);
                try tl.append(arena, .{ .key = "X-Blocked-By", .value = value });
                try what.append(arena, "blockers");
            }
            if (spec.name) |n| {
                try checkName(n);
                try tl.append(arena, .{ .key = "Name", .value = n });
                try what.append(arena, "name");
            }
            if (spec.due) |d| {
                const text = switch (d) {
                    .set => |date| if (date.isValid())
                        try std.fmt.allocPrint(arena, "{f}", .{date})
                    else
                        return error.InvalidValue,
                    .clear => "",
                };
                try tl.append(arena, .{ .key = "X-Due-Date", .value = text });
                try what.append(arena, "due date");
            }
            if (spec.status) |s| {
                try tl.append(arena, .{ .key = "X-Milestone-Status", .value = @tagName(s) });
            }
            if (spec.description) |d| {
                if (d.len > limits.max_body_bytes) return error.TooLong;
                const event = fields_fmt.Event.description_edit.text();
                try tl.append(arena, .{ .key = "X-Event", .value = event });
                try what.append(arena, "description");
            }
            if (tl.items.len == 0) return error.NothingToEdit;
            for (tl.items) |x| if (x.value.len > limits.max_trailer_value_bytes)
                return error.TooLong;
            // A rename, or a retired one back: the name must be free. One
            // that can't be read is left to the write to refuse.
            if (spec.name != null or spec.status != null) {
                const all = listed orelse try self.list(arena);
                if (findIn(all, id)) |current| {
                    const name = spec.name orelse current.name;
                    const status = spec.status orelse current.status;
                    const joins = status != .retired and
                        (current.status == .retired or !std.mem.eql(u8, name, current.name));
                    if (joins and nameTaken(all, id, name) != null)
                        return error.MilestoneNameTaken;
                }
            }
            const given = repo_mod.givenMessage(spec.message);
            const subject = given orelse if (spec.status) |s| switch (s) {
                .completed => "Complete milestone",
                .retired => "Retire milestone",
                .open => "Reopen milestone",
            } else try std.fmt.allocPrint(
                arena,
                "Update {s}",
                .{try std.mem.join(arena, ", ", what.items)},
            );
            // With a new description, that is the body. Otherwise the
            // message may have a body of its own, as for issues.
            const message = if (spec.description) |d|
                try trailers.build(arena, repo_mod.splitMessage(subject).subject, d, tl.items)
            else blk: {
                const split = repo_mod.splitMessage(subject);
                break :blk try trailers.build(arena, split.subject, split.body, tl.items);
            };
            const name = try repo_mod.milestoneRefName(arena, id);
            const new_name = spec.name orelse {
                if (spec.status == .completed) return self.repo.appendMilestone(
                    arena,
                    name,
                    spec.author,
                    expect,
                    CompleteBuilder{ .catalog = self, .id = id, .text = message },
                );
                const fixed: R.FixedEdit = .{ .text = message };
                return self.repo.appendMilestone(arena, name, spec.author, expect, fixed);
            };
            // A rename, completing too or not: the milestone's commit and
            // the issues' restatements in one transaction, the restatements
            // found afresh on every attempt.
            var tip: Oid = undefined;
            var guard: repo_mod.Guarded.Bump = undefined;
            const more: OneCommit = .{
                .catalog = self,
                .id = id,
                .name = name,
                .text = message,
                .author = spec.author,
                .expect = expect,
                .complete = spec.status == .completed,
                .restate = new_name,
                .tip = &tip,
                .guard = &guard,
            };
            _ = try self.restater().editBatchWith(arena, &.{}, more);
            return tip;
        }

        /// The repo that writes a rename's restatements: without a send
        /// policy, which refuses a `Milestone` edit (`mirror.sender`). The
        /// restatements copy the catalog's name for upstream readers; they
        /// aren't the user's edit of the issues, and sending keeps
        /// milestones local.
        fn restater(self: Self) R {
            var repo = self.repo;
            repo.policy = null;
            return repo;
        }

        /// After a rename, `Milestone: <name>` on every issue that links
        /// the milestone and still has another name written, so upstream,
        /// which knows only that text, shows the new one (format.md §6).
        /// Written with the rename, in one transaction. Each expects the
        /// issue as read: a change in between retries the rename.
        fn restatements(
            self: Self,
            arena: Allocator,
            id: []const u8,
            name: []const u8,
            author: ?repo_mod.Signature,
        ) Error![]const R.BatchEdit {
            var edits: std.ArrayList(R.BatchEdit) = .empty;
            // Issues that can't be loaded are left out, as in the guards.
            for (try self.repo.loadForGuards(arena)) |issue| {
                const linked = issue.milestone_id orelse continue;
                if (!std.mem.eql(u8, linked, id)) continue;
                if (issue.milestone) |text| if (std.mem.eql(u8, text, name)) continue;
                try edits.append(arena, .{
                    .ref_name = try repo_mod.refNameOf(arena, issue.id),
                    .spec = .{
                        .milestone = .{ .text = name },
                        .message = "Rename milestone",
                        .author = author,
                        .expect = issue.tip,
                    },
                });
            }
            return edits.items;
        }

        /// A rename's commit in an issue batch's transaction, with the
        /// restatements as the batch's edits and, completing too, the
        /// completion's guards. Not written when it changes nothing.
        const OneCommit = struct {
            catalog: Self,
            id: []const u8,
            name: []const u8,
            text: []const u8,
            author: ?repo_mod.Signature,
            expect: ?Oid,
            complete: bool,
            /// The new name, restated on the issues.
            restate: []const u8,
            /// The new tip, of the last attempt.
            tip: *Oid,
            /// The milestone's guard ref, read before the issues: an issue
            /// linked after that moves it, and the attempt is retried.
            guard: *repo_mod.Guarded.Bump,

            pub fn edits(c: OneCommit, arena: Allocator) Error![]const R.BatchEdit {
                c.guard.* = try c.catalog.repo.readGuardRef(arena, c.id);
                return c.catalog.restatements(arena, c.id, c.restate, c.author);
            }

            pub fn ops(
                c: OneCommit,
                arena: Allocator,
                out: *std.ArrayList(RefUpdate),
            ) Error!void {
                const repo = c.catalog.repo;
                const tip = (try repo.backend.resolveRef(c.name)) orelse
                    return error.ReferenceNotFound;
                if (c.expect) |want| if (!want.eql(tip)) return error.VersionMismatch;
                // Loaded like any write's, for the history limits.
                const commits = try repo.loadCommits(arena, tip);
                const ref: repo_mod.IssueRef = .{ .name = c.name, .tip = tip };
                const current = try issue_model.materialize(arena, ref.id(), tip, commits);
                const message = try repo.stampAuthor(arena, c.text);
                const who = try repo.identity(arena, c.author);
                const guard = c.guard.*;
                const pin: RefUpdate = .{ .name = guard.name, .op = .{ .verify = guard.old } };
                c.tip.* = tip;
                if (try issue_model.changesNothing(arena, commits, tip, .{
                    .oid = .{ .object_format = tip.object_format, .bytes = @splat(0) },
                    .parents = &.{tip},
                    .author = who.author,
                    .committer = who.committer,
                    .message = message,
                })) return out.append(arena, pin);
                // Its issues pinned. Its own read of the guard ref is later
                // than ours, which is the one moved below.
                const members: []const RefUpdate = if (c.complete) (try (CompleteBuilder{
                    .catalog = c.catalog,
                    .id = c.id,
                    .text = c.text,
                }).guard(arena, current)).verify else &.{};
                c.tip.* = try repo.writeCommit(arena, &.{tip}, who, message);
                try out.append(
                    arena,
                    .{ .name = c.name, .op = .{ .update = .{ .new = c.tip.*, .old = tip } } },
                );
                try out.appendSlice(arena, members);
                // Completing moves the guard ref, as `CompleteBuilder` does.
                const move: RefUpdate = .{
                    .name = guard.name,
                    .op = repo_mod.moveOp(guard.old, c.tip.*),
                };
                try out.append(arena, if (c.complete) move else pin);
            }

            pub fn moved(c: OneCommit) Error!bool {
                const want = c.expect orelse return false;
                const now = (try c.catalog.repo.backend.resolveRef(c.name)) orelse
                    return error.ReferenceNotFound;
                return !now.eql(want);
            }
        };

        /// A milestone's new due date, for `editBatch`.
        pub const DueEdit = struct {
            id: []const u8,
            due: repo_mod.EditSpec.DateEdit,
            expect: ?Oid = null,
            author: ?repo_mod.Signature = null,
        };

        /// What `editBatch` wrote.
        pub const BatchResult = struct {
            issues: []R.EditResult,
            /// The milestones' new tips, in the order of the due edits.
            milestones: []Oid,
        };

        /// Issue edits and milestones' due dates, in one ref transaction:
        /// all of it or none. See `Repo.editBatch`; `options` as for
        /// `Repo.update`.
        pub fn editBatch(
            self_in: Self,
            arena: Allocator,
            issue_edits: []const R.BatchEdit,
            dues: []const DueEdit,
            options: repo_mod.WriteOptions,
        ) Error!BatchResult {
            const self = self_in.withOptions(options);
            for (dues, 0..) |d, n| {
                if (!uuid_fmt.isCanonical(d.id)) return error.ReferenceNotFound;
                if (d.due == .set and !d.due.set.isValid()) return error.InvalidValue;
                for (dues[0..n]) |prev| if (std.mem.eql(
                    u8,
                    prev.id,
                    d.id,
                )) return error.DuplicateEdit;
            }
            const tips = try arena.alloc(Oid, dues.len);
            const more: DueCommits = .{ .catalog = self, .dues = dues, .tips = tips };
            const issues = try self.repo.editBatchWith(arena, issue_edits, more);
            return .{ .issues = issues, .milestones = tips };
        }

        const DueCommits = struct {
            catalog: Self,
            dues: []const DueEdit,
            /// Each attempt's new tips.
            tips: []Oid,

            pub fn ops(
                c: DueCommits,
                arena: Allocator,
                out: *std.ArrayList(RefUpdate),
            ) Error!void {
                const repo = c.catalog.repo;
                for (c.dues, c.tips) |d, *new| {
                    const name = try repo_mod.milestoneRefName(arena, d.id);
                    const tip = (try repo.backend.resolveRef(
                        name,
                    )) orelse return error.ReferenceNotFound;
                    if (d.expect) |want| if (!want.eql(tip)) return error.VersionMismatch;
                    // Loaded like any write's, for the history limits.
                    _ = try repo.load(arena, .{ .name = name, .tip = tip });
                    const text = switch (d.due) {
                        .set => |date| try std.fmt.allocPrint(arena, "{f}", .{date}),
                        .clear => "",
                    };
                    const message = try repo.stampAuthor(arena, try trailers.build(
                        arena,
                        "Update due date",
                        "",
                        &.{.{ .key = "X-Due-Date", .value = text }},
                    ));
                    const who = try repo.identity(arena, d.author);
                    new.* = try repo.writeCommit(arena, &.{tip}, who, message);
                    try out.append(
                        arena,
                        .{ .name = name, .op = .{ .update = .{ .new = new.*, .old = tip } } },
                    );
                }
            }

            pub fn moved(c: DueCommits) Error!bool {
                const repo = c.catalog.repo;
                var buf: [128]u8 = undefined;
                for (c.dues) |d| if (d.expect) |want| {
                    const name = std.fmt.bufPrint(
                        &buf,
                        "{s}{s}",
                        .{ ref_prefix, d.id },
                    ) catch return true;
                    const now = (try repo.backend.resolveRef(
                        name,
                    )) orelse return error.ReferenceNotFound;
                    if (!now.eql(want)) return true;
                };
                return false;
            }
        };

        /// Every non-deleted issue in the milestone has to be done, and
        /// each gets a verify line. Writes that add work pin the milestone
        /// ref and move its guard ref, see `repo.guard_ref_prefix`.
        const CompleteBuilder = struct {
            /// A commit that changes nothing isn't written.
            pub const skip_unchanged = true;

            catalog: Self,
            id: []const u8,
            text: []const u8,

            pub fn message(
                c: CompleteBuilder,
                arena: Allocator,
                current: Issue,
            ) Error![]const u8 {
                _ = arena;
                _ = current;
                return c.text;
            }

            pub fn guard(
                c: CompleteBuilder,
                arena: Allocator,
                current: Issue,
            ) Error!repo_mod.Guarded {
                // Before reading the issues, so new work conflicts.
                const bump = try arena.dupe(repo_mod.Guarded.Bump, &.{
                    try c.catalog.repo.readGuardRef(arena, c.id),
                });
                const all = try c.catalog.list(arena);
                var verify: std.ArrayList(RefUpdate) = .empty;
                // The milestones it is blocked by are reached first; each
                // is pinned, so reopening one meanwhile conflicts.
                for (current.blocked_by) |blocker| {
                    const m = findIn(all, blocker) orelse continue;
                    if (m.status == .open) return error.BlockedMilestone;
                    try verify.append(arena, .{
                        .name = try repo_mod.milestoneRefName(arena, m.id),
                        .op = .{ .verify = m.tip },
                    });
                }
                // A retired milestone has no issues in the projection, but
                // completing it brings them back: count them as if open.
                const known = try infosOf(arena, all);
                for (known) |*info| {
                    if (std.mem.eql(u8, info.id, c.id)) info.status = .open;
                }
                const issues = try c.catalog.repo.loadForGuards(arena);
                const proj = try c.catalog.projectWith(arena, issues, known, null);
                for (proj.issues, proj.milestone, 0..) |issue, m, i| {
                    if (!proj.isWork(@intCast(i))) continue;
                    if (!std.mem.eql(u8, m orelse continue, c.id)) continue;
                    if (!proj.isDone(@intCast(i))) return error.OpenWorkInMilestone;
                    try verify.append(arena, .{
                        .name = try repo_mod.refNameOf(arena, issue.id),
                        .op = .{ .verify = issue.tip },
                    });
                }
                return .{ .verify = verify.items, .bump = bump };
            }
        };

        /// For projection options.
        pub fn infos(self: Self, arena: Allocator) Error![]projection_mod.MilestoneInfo {
            return infosOf(arena, try self.list(arena));
        }

        fn infosOf(
            arena: Allocator,
            all: []const Milestone,
        ) Allocator.Error![]projection_mod.MilestoneInfo {
            const out = try arena.alloc(projection_mod.MilestoneInfo, all.len);
            for (all, out) |m, *info| info.* = .{ .id = m.id, .status = m.status, .name = m.name };
            return out;
        }

        pub const ProjectOptions = struct {
            /// For the default workflow state. Null takes the repo's
            /// `workflow_states`, or the built-in states without valid ones.
            workflow: ?[]const []const u8 = null,
            /// The milestones, if already loaded. Null loads them.
            milestones: ?[]const Milestone = null,
        };

        /// `projection.build` over `issues` (every issue, or `loadAround`'s)
        /// with the repo's limits and done states and the milestones'
        /// statuses: what front ends show.
        pub fn project(
            self: Self,
            arena: Allocator,
            issues: []const Issue,
            options: ProjectOptions,
        ) Error!projection_mod.Projection {
            const milestones = if (options.milestones) |ms|
                try infosOf(arena, ms)
            else
                try self.infos(arena);
            return self.projectWith(arena, issues, milestones, options.workflow);
        }

        fn projectWith(
            self: Self,
            arena: Allocator,
            issues: []const Issue,
            milestones: []const projection_mod.MilestoneInfo,
            workflow: ?[]const []const u8,
        ) Error!projection_mod.Projection {
            return projection_mod.build(arena, issues, .{
                .max_depth = self.repo.limits.max_depth,
                .workflow = workflow orelse self.repo.workflowStates() orelse
                    &fields_fmt.default_workflow,
                .milestones = milestones,
                .done_states = self.repo.doneStates(),
            });
        }

        /// Issues that can't be loaded are left out, as in the guards.
        fn projection(self: Self, arena: Allocator) Error!projection_mod.Projection {
            return self.project(arena, try self.repo.loadForGuards(arena), .{});
        }

        /// Closed and total leaves.
        pub fn progress(
            self: Self,
            arena: Allocator,
            id: []const u8,
        ) Error!projection_mod.Progress {
            const proj = try self.projection(arena);
            return proj.milestoneProgress(arena, id);
        }
    };
}

/// One of the milestones `m` is blocked by is open.
pub fn blockedIn(all: []const Milestone, m: Milestone) bool {
    for (m.blocked_by) |id| {
        const blocker = findIn(all, id) orelse continue;
        if (blocker.status == .open) return true;
    }
    return false;
}

/// The names rule: no two milestones that aren't retired (open or
/// completed) have one name, compared byte for byte as `resolve` and
/// `choose` compare it. A retired one answers to its ID only, so its name
/// is free. Returns the one other than `self_id` that has `name`. Clones
/// that each made one, merged, can still bring two (`git issue fsck`
/// notes them).
pub fn nameTaken(all: []const Milestone, self_id: ?[]const u8, name: []const u8) ?Milestone {
    for (all) |m| {
        if (m.status == .retired or !std.mem.eql(u8, m.name, name)) continue;
        if (self_id) |me| if (std.mem.eql(u8, m.id, me)) continue;
        return m;
    }
    return null;
}

pub fn findIn(all: []const Milestone, id: []const u8) ?Milestone {
    for (all) |m| if (std.mem.eql(u8, m.id, id)) return m;
    return null;
}

/// `current` with `add` and without `remove`, in order and without
/// duplicates. Added ones must be in `all`, not `self_id`, and not lead
/// back to it through their own blockers.
fn blockerSet(
    arena: Allocator,
    all: []const Milestone,
    self_id: ?[]const u8,
    current: []const []const u8,
    add: []const []const u8,
    remove: []const []const u8,
) error{ OutOfMemory, ReferenceNotFound, BlocksItself, BlockerCycle }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (current) |id| try appendNew(arena, &out, id, remove);
    for (add) |id| {
        if (findIn(all, id) == null) return error.ReferenceNotFound;
        if (self_id) |me| {
            if (std.mem.eql(u8, id, me)) return error.BlocksItself;
            if (try reaches(arena, all, id, me)) return error.BlockerCycle;
        }
        try appendNew(arena, &out, id, remove);
    }
    return out.items;
}

fn appendNew(
    arena: Allocator,
    out: *std.ArrayList([]const u8),
    id: []const u8,
    remove: []const []const u8,
) Allocator.Error!void {
    for (remove) |r| if (std.mem.eql(u8, r, id)) return;
    for (out.items) |o| if (std.mem.eql(u8, o, id)) return;
    try out.append(arena, id);
}

/// Whether `target` is `from` or among the milestones `from` is blocked
/// by, through any number of them.
pub fn reaches(
    arena: Allocator,
    all: []const Milestone,
    from: []const u8,
    target: []const u8,
) Allocator.Error!bool {
    var stack: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    try stack.append(arena, from);
    while (stack.pop()) |id| {
        if (std.mem.eql(u8, id, target)) return true;
        if ((try seen.getOrPut(arena, id)).found_existing) continue;
        const m = findIn(all, id) orelse continue;
        try stack.appendSlice(arena, m.blocked_by);
    }
    return false;
}

/// `sorted` with every milestone after the ones it is blocked by, keeping
/// the given order otherwise: each step takes the first one whose blockers
/// are all placed. Unknown blockers don't count; a loop (concurrent edits
/// can make one, `fsck` reports it) keeps the given order for its members.
pub fn orderByBlockers(arena: Allocator, sorted: []Milestone) Allocator.Error![]Milestone {
    const placed = try arena.alloc(bool, sorted.len);
    @memset(placed, false);
    const out = try arena.alloc(Milestone, sorted.len);
    var n: usize = 0;
    while (n < sorted.len) {
        const next = for (sorted, 0..) |m, i| {
            if (placed[i]) continue;
            if (ready(sorted, placed, m)) break i;
        } else for (placed, 0..) |p, i| {
            if (!p) break i; // a loop: the first left
        } else unreachable;
        placed[next] = true;
        out[n] = sorted[next];
        n += 1;
    }
    return out;
}

fn ready(all: []const Milestone, placed: []const bool, m: Milestone) bool {
    for (m.blocked_by) |id| for (all, placed) |o, p| {
        if (!p and std.mem.eql(u8, o.id, id)) return false;
    };
    return true;
}

fn checkName(n: []const u8) error{InvalidText}!void {
    if (std.mem.trim(u8, n, " \t").len == 0 or std.mem.findAny(u8, n, "\r\n") != null or
        n.len > 256) return error.InvalidText;
}

const testing = std.testing;
const GitSim = @import("../backend/GitSim.zig");
const TestRepo = @import("test_repo.zig").TestRepo;

fn refOf(a: Allocator, id: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "refs/issues/{s}", .{id});
}

fn loadIssue(repo: anytype, a: Allocator, id: []const u8) !Issue {
    return repo.load(a, (try repo.resolve(a, id)).one);
}

test "catalog" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, _ = try fx.open(51);
    const cat = Catalog(GitSim).init(sim);

    const v1 = try cat.create(arena, .{
        .name = "v1.0",
        .due = .{ .year = 2026, .month = 12, .day = 1 },
        .description = "First.",
    }, .{});
    const later = try cat.create(arena, .{ .name = "Later" }, .{});
    _ = later;
    const all = try cat.list(arena);
    try testing.expectEqual(@as(usize, 2), all.len);
    try testing.expectEqualStrings("v1.0", all[0].name); // dated first
    try testing.expectEqual(fields_fmt.MilestoneStatus.open, all[0].status);
    try testing.expectEqualStrings("First.", all[0].description);

    try testing.expectEqualStrings("v1.0", (try cat.resolve(arena, "v1.0")).one.name);
    try testing.expectEqualStrings(
        "v1.0",
        (try cat.resolve(arena, uuid_fmt.shortId(v1.id))).one.name,
    );
    try testing.expect(try cat.resolve(arena, "nope") == .none);

    _ = try cat.edit(arena, v1.id, .{ .name = "v1.0 GA", .due = .clear }, .{});
    _ = try cat.edit(arena, v1.id, .{ .description = "Ships it." }, .{});
    _ = try cat.edit(arena, v1.id, .{ .status = .retired }, .{});
    const m = (try cat.find(arena, v1.id)).?;
    try testing.expectEqualStrings("v1.0 GA", m.name);
    try testing.expect(m.due == null);
    try testing.expectEqual(fields_fmt.MilestoneStatus.retired, m.status);
    try testing.expectEqualStrings("Ships it.", m.description);
    try testing.expect(try cat.resolve(arena, "v1.0 GA") == .retired_name);
    try testing.expectError(
        error.InvalidValue,
        cat.create(arena, .{ .name = "x", .due = .{ .year = 2026, .month = 2, .day = 30 } }, .{}),
    );
    try testing.expectError(error.NothingToEdit, cat.edit(arena, v1.id, .{}, .{}));
}

test "milestone sync" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const origin: []const GitSim.World.ConfigEntry = &.{
        .{ .key = "remote.origin.url", .value = "sim:hub" },
    };
    var world: GitSim.World = .{ .seed = 53, .clones = &.{
        .{ .name = "alice", .config = origin },
        .{ .name = "bob", .config = origin },
        .{ .name = "hub" },
    } };
    const Sync = @import("sync.zig").Sync(GitSim);

    var a = try GitSim.init(arena, &world, 0);
    const v1 = try Catalog(GitSim).init(&a).create(arena, .{ .name = "v1" }, .{});
    _ = try Sync.init(&a).sync(arena, "origin", .{});
    try a.commit();

    var bob = try GitSim.init(arena, &world, 1);
    const first = try Sync.init(&bob).sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 1), first.merge.count(.created));
    const Ns = @import("sync.zig").Namespace;
    try testing.expectEqual(Ns.milestones, first.merge.entries[0].namespace);
    _ = try Catalog(GitSim).init(&bob).edit(arena, v1.id, .{ .name = "v1 (bob)" }, .{});
    _ = try Sync.init(&bob).sync(arena, "origin", .{});
    try bob.commit();

    a = try GitSim.init(arena, &world, 0);
    _ = try Catalog(GitSim).init(&a).edit(arena, v1.id, .{ .name = "v1 (alice)" }, .{});
    const merged = try Sync.init(&a).sync(arena, "origin", .{});
    try testing.expectEqual(@as(usize, 1), (try merged.conflicted(arena)).len);
    const m = (try Catalog(GitSim).init(&a).find(arena, v1.id)).?;
    try testing.expectEqual(@as(usize, 1), m.conflicts.len); // one name kept, the other reported
    const tip = (try a.readObject(arena, m.tip)).?;
    try testing.expect(std.mem.find(u8, tip.data, "Merge milestone\n") != null);
}

fn complete(cat: Catalog(GitSim), arena: Allocator, id: []const u8) !Oid {
    return cat.edit(arena, id, .{ .status = .completed }, .{});
}

test "issues in milestones" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(53);
    const cat = Catalog(GitSim).init(sim);

    const v1 = try cat.create(arena, .{ .name = "v1" }, .{});
    const mid = v1.id;
    const epic = try repo.create(arena, .{ .title = "Epic", .milestone = .linked(mid) }, .{});
    const task = try repo.create(arena, .{ .title = "Task", .parent = epic.id }, .{});
    const other = try repo.create(arena, .{
        .title = "Other",
        .parent = epic.id,
        .milestone = .{ .link = .none },
    }, .{});

    // The catalog name is the readable Milestone. Task inherits, Other opts
    // out.
    var proj = try cat.projection(arena);
    const e = proj.find(epic.id).?;
    try testing.expectEqualStrings("v1", proj.issues[e].field("Milestone").?);
    try testing.expectEqualStrings(mid, proj.milestone[proj.find(task.id).?].?);
    try testing.expect(proj.milestone[proj.find(other.id).?] == null);
    try testing.expectEqual(
        projection_mod.Progress{ .closed = 0, .total = 1 },
        try cat.progress(arena, mid),
    );

    // Every member has to be closed, Epic too, not only the leaf.
    try testing.expectError(error.OpenWorkInMilestone, complete(cat, arena, mid));
    _ = try repo.setState(arena, try refOf(arena, task.id), .{ .state = .closed }, .{});
    try testing.expectError(error.OpenWorkInMilestone, complete(cat, arena, mid));
    _ = try repo.setState(arena, try refOf(arena, other.id), .{ .state = .closed }, .{});
    _ = try repo.setState(arena, try refOf(arena, epic.id), .{ .state = .closed }, .{});
    _ = try cat.edit(arena, mid, .{ .status = .completed }, .{});

    try testing.expectError(
        error.MilestoneCompleted,
        repo.setState(arena, try refOf(arena, epic.id), .{ .state = .open }, .{}),
    );
    try testing.expectError(
        error.MilestoneCompleted,
        repo.create(arena, .{ .title = "Late", .milestone = .linked(mid) }, .{}),
    );
    const loose = try repo.create(arena, .{ .title = "Loose" }, .{});
    try testing.expectError(error.MilestoneCompleted, repo.edit(
        arena,
        try refOf(arena, loose.id),
        .{ .milestone = .linked(mid) },
        .{},
    ));
    _ = try repo.setDeleted(arena, try refOf(arena, loose.id), .{}, .{});
    _ = try cat.edit(arena, mid, .{ .status = .open }, .{});
    _ = try repo.setDeleted(arena, try refOf(arena, loose.id), .{ .deleted = false }, .{});
    _ = try repo.edit(arena, try refOf(arena, loose.id), .{ .milestone = .linked(mid) }, .{});
    _ = try repo.setDeleted(arena, try refOf(arena, loose.id), .{}, .{});
    _ = try cat.edit(arena, mid, .{ .status = .completed }, .{});
    try testing.expectError(
        error.MilestoneCompleted,
        repo.setDeleted(arena, try refOf(arena, loose.id), .{ .deleted = false }, .{}),
    );

    // Retired: can't be selected, members show the problem.
    _ = try cat.edit(arena, mid, .{ .status = .retired }, .{});
    try testing.expectError(error.MilestoneRetired, repo.edit(
        arena,
        try refOf(arena, other.id),
        .{ .milestone = .linked(mid) },
        .{},
    ));
    proj = try cat.projection(arena);
    var retired: usize = 0;
    for (proj.problems) |p| {
        if (p.kind == .milestone_retired) retired += 1;
    }
    try testing.expectEqual(@as(usize, 1), retired); // Epic: the explicit one
}

test "a rename restates Milestone on the issues that link it" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(53);
    const cat = Catalog(GitSim).init(sim);

    const v1 = try cat.create(arena, .{ .name = "v1" }, .{});
    const epic = try repo.create(arena, .{ .title = "Epic", .milestone = .linked(v1.id) }, .{});
    const task = try repo.create(arena, .{ .title = "Task", .parent = epic.id }, .{});
    const text = try repo.create(arena, .{ .title = "Text", .milestone = .named("v1") }, .{});
    _ = try repo.setState(arena, try refOf(arena, task.id), .{ .state = .closed }, .{});
    _ = try repo.setState(arena, try refOf(arena, epic.id), .{ .state = .closed }, .{});
    // Completed: the restatement links nothing new, so it is allowed.
    _ = try cat.edit(arena, v1.id, .{ .status = .completed }, .{});
    _ = try cat.edit(arena, v1.id, .{ .name = "v1.0" }, .{});

    const e = try loadIssue(repo, arena, epic.id);
    try testing.expectEqualStrings("v1.0", e.field("Milestone").?);
    try testing.expectEqualStrings(v1.id, e.milestone_id.?);
    try testing.expectEqualStrings("Rename milestone", e.comments[e.comments.len - 1].subject);
    // Inheriting: nothing written to write over. Plain text: no link.
    const t = try loadIssue(repo, arena, task.id);
    try testing.expect(t.field("Milestone") == null);
    const x = try loadIssue(repo, arena, text.id);
    try testing.expectEqualStrings("v1", x.field("Milestone").?);

    // Nothing left to restate: the issue isn't written again.
    _ = try cat.edit(arena, v1.id, .{ .due = .clear }, .{});
    _ = try cat.edit(arena, v1.id, .{ .name = "v1.0" }, .{});
    const again = try loadIssue(repo, arena, epic.id);
    try testing.expect(again.tip.eql(e.tip));
}

test "a rename restates Milestone under a policy that refuses milestone edits" {
    // As a clone that sends through a forge (`mirror.sender`): its own
    // milestone edits are refused, a rename's restatements aren't.
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, var repo = try fx.open(54);
    const NoMilestones = struct {
        fn check(
            _: *anyopaque,
            _: Allocator,
            _: ?*const Issue,
            what: repo_mod.Repo(GitSim).PolicyWrite,
        ) ?repo_mod.Repo(GitSim).Refusal {
            return switch (what) {
                .update => |u| if (u.edit.milestone != null)
                    .{ .key = "Milestone", .why = "not here" }
                else
                    null,
                .create => null,
            };
        }
    };
    var context: u8 = 0;
    const cat0 = Catalog(GitSim).init(sim);
    const v1 = try cat0.create(arena, .{ .name = "v1" }, .{});
    const done = try cat0.create(arena, .{ .name = "done" }, .{});
    const a = try repo.create(arena, .{ .title = "A", .milestone = .linked(v1.id) }, .{});
    const b = try repo.create(arena, .{ .title = "B", .milestone = .linked(done.id) }, .{});
    _ = try repo.setState(arena, try refOf(arena, b.id), .{ .state = .closed }, .{});

    repo.policy = .{ .context = &context, .check = NoMilestones.check };
    try testing.expectError(error.NotAllowedHere, repo.update(
        arena,
        try refOf(arena, a.id),
        .{ .edit = .{ .milestone = .{ .text = "x" } } },
        .{},
    ));
    const cat = Catalog(GitSim).fromRepo(repo);
    _ = try cat.edit(arena, v1.id, .{ .name = "v1.0" }, .{});
    try testing.expectEqualStrings("v1.0", (try loadIssue(repo, arena, a.id)).field("Milestone").?);
    // Renamed and completed at once: in the same transaction.
    _ = try cat.edit(arena, done.id, .{ .name = "shipped", .status = .completed }, .{});
    try testing.expectEqualStrings(
        "shipped",
        (try loadIssue(repo, arena, b.id)).field("Milestone").?,
    );
}

const RacingSim = @import("racing_sim.zig").RacingSim;

fn milestoneText(repo: anytype, a: Allocator, id: []const u8) ![]const u8 {
    return (try loadIssue(repo, a, id)).field("Milestone") orelse "";
}

test "a rename finds its restatements again when an issue is linked or relinked meanwhile" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(55);
    const cat0 = Catalog(GitSim).init(sim);
    const v1 = try cat0.create(arena, .{ .name = "v1" }, .{});
    const w = try cat0.create(arena, .{ .name = "w" }, .{});
    const a = try repo.create(arena, .{ .title = "A", .milestone = .linked(v1.id) }, .{});
    const b = try repo.create(arena, .{ .title = "B" }, .{});

    // B is linked between the rename's read and its write, with the old
    // name: the guard ref moved, the retry restates B too.
    var racing: RacingSim = .{ .sim = sim, .race = .{
        .ref = try refOf(arena, b.id),
        .message = "",
        .link_to = v1.id,
    } };
    const cat = Catalog(RacingSim).init(&racing);
    _ = try cat.edit(arena, v1.id, .{ .name = "v1.0" }, .{});
    try testing.expect(racing.race == null);
    const lb = try loadIssue(repo, arena, b.id);
    try testing.expectEqualStrings(v1.id, lb.milestone_id.?);
    try testing.expectEqualStrings("v1.0", lb.field("Milestone").?);
    try testing.expectEqualStrings("v1.0", (try loadIssue(repo, arena, a.id)).field("Milestone").?);

    // A moves to w meanwhile: the retry leaves it alone, named for w.
    racing.race = .{ .ref = try refOf(arena, a.id), .message = "", .link_to = w.id };
    _ = try cat.edit(arena, v1.id, .{ .name = "v1.1" }, .{});
    try testing.expect(racing.race == null);
    const la = try loadIssue(repo, arena, a.id);
    try testing.expectEqualStrings(w.id, la.milestone_id.?);
    try testing.expectEqualStrings("w", la.field("Milestone").?);
    try testing.expectEqualStrings("v1.1", (try loadIssue(repo, arena, b.id)).field("Milestone").?);
    try testing.expectEqualStrings("v1.1", (try cat0.find(arena, v1.id)).?.name);
}

test "rename and complete: one transaction, retried from fresh state" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(56);
    const cat0 = Catalog(GitSim).init(sim);
    const v1 = try cat0.create(arena, .{ .name = "v1" }, .{});
    const a = try repo.create(arena, .{ .title = "A", .milestone = .linked(v1.id) }, .{});
    const b = try repo.create(arena, .{ .title = "B" }, .{});
    const open = try repo.create(arena, .{ .title = "Open" }, .{});
    for ([_][]const u8{ a.id, b.id }) |id| {
        _ = try repo.setState(arena, try refOf(arena, id), .{ .state = .closed }, .{});
    }

    // Open work linked meanwhile: neither the completion nor the rename
    // nor any restatement is written.
    const before = try loadIssue(repo, arena, a.id);
    var racing: RacingSim = .{ .sim = sim, .race = .{
        .ref = try refOf(arena, open.id),
        .message = "",
        .link_to = v1.id,
    } };
    const cat = Catalog(RacingSim).init(&racing);
    try testing.expectError(
        error.OpenWorkInMilestone,
        cat.edit(arena, v1.id, .{ .name = "shipped", .status = .completed }, .{}),
    );
    const m = (try cat0.find(arena, v1.id)).?;
    try testing.expectEqualStrings("v1", m.name);
    try testing.expectEqual(fields_fmt.MilestoneStatus.open, m.status);
    try testing.expect((try loadIssue(repo, arena, a.id)).tip.eql(before.tip));

    // Closed work linked meanwhile: restated with the rest.
    _ = try repo.edit(arena, try refOf(arena, open.id), .{ .milestone = .{ .link = .none } }, .{});
    racing.race = .{ .ref = try refOf(arena, b.id), .message = "", .link_to = v1.id };
    _ = try cat.edit(arena, v1.id, .{ .name = "shipped", .status = .completed }, .{});
    try testing.expect(racing.race == null);
    const done = (try cat0.find(arena, v1.id)).?;
    try testing.expectEqualStrings("shipped", done.name);
    try testing.expectEqual(fields_fmt.MilestoneStatus.completed, done.status);
    for ([_][]const u8{ a.id, b.id }) |id| {
        try testing.expectEqualStrings("shipped", try milestoneText(repo, arena, id));
    }

    // A rerun repairs a text left behind, here written by hand.
    _ = try repo.edit(arena, try refOf(arena, a.id), .{ .milestone = .{ .text = "old" } }, .{});
    const tip = done.tip;
    _ = try cat0.edit(arena, v1.id, .{ .name = "shipped", .status = .completed }, .{});
    try testing.expectEqualStrings("shipped", try milestoneText(repo, arena, a.id));
    try testing.expect((try cat0.find(arena, v1.id)).?.tip.eql(tip)); // nothing to change there
}

test "milestone guards: retired, inherited work, damaged issues" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(57);
    const cat = Catalog(GitSim).init(sim);

    // Issue writes don't reach milestones, and an ID goes with explicit.
    const m1 = (try cat.create(arena, .{ .name = "m1" }, .{})).id;
    const m2 = (try cat.create(arena, .{ .name = "m2" }, .{})).id;
    const m2_ref = try repo_mod.milestoneRefName(arena, m2);
    try testing.expectError(
        error.InvalidIssueRef,
        repo.setState(arena, m2_ref, .{ .state = .closed }, .{}),
    );
    try testing.expectError(
        error.InvalidValue,
        repo.create(
            arena,
            .{ .title = "x", .milestone = .{ .text = "x", .link = .{ .id = m1 } } },
            .{},
        ),
    );

    // A retired milestone still needs its work closed to complete.
    const open = try repo.create(arena, .{ .title = "Open", .milestone = .linked(m2) }, .{});
    _ = try cat.edit(arena, m2, .{ .status = .retired }, .{});
    try testing.expectError(error.OpenWorkInMilestone, complete(cat, arena, m2));
    _ = try cat.edit(arena, m2, .{ .status = .open }, .{});
    _ = try repo.setState(arena, try refOf(arena, open.id), .{ .state = .closed }, .{});

    // Restoring a closed issue would bring the open work below it along:
    // refused, the issue would be closed over open work.
    const root = try repo.create(arena, .{ .title = "Root", .milestone = .linked(m1) }, .{});
    const mid = try repo.create(arena, .{
        .title = "Mid",
        .parent = root.id,
        .milestone = .linked(m2),
    }, .{});
    const leaf = try repo.create(arena, .{ .title = "Leaf", .parent = mid.id }, .{});
    for ([_][]const u8{ leaf.id, mid.id }) |id| {
        _ = try repo.setState(arena, try refOf(arena, id), .{ .state = .closed }, .{});
    }
    for ([_][]const u8{ leaf.id, mid.id }) |id| {
        _ = try repo.setDeleted(arena, try refOf(arena, id), .{}, .{});
    }
    // A damaged issue doesn't stop completing.
    const blob = try sim.writeObject(.blob, "not a commit");
    const damaged = "refs/issues/0b8c7a52-3f1e-4d2a-9b6c-5e4f3a2b1c0d";
    try sim.updateRefs(&.{.{ .name = damaged, .op = .{ .create = blob } }});
    _ = try complete(cat, arena, m2);
    _ = try repo.setDeleted(arena, try refOf(arena, leaf.id), .{ .deleted = false }, .{});
    _ = try repo.setState(arena, try refOf(arena, leaf.id), .{ .state = .open }, .{});
    try testing.expectError(
        error.OpenDescendants,
        repo.setDeleted(arena, try refOf(arena, mid.id), .{ .deleted = false }, .{}),
    );

    // A name, a due date and a description in one commit.
    const before = (try cat.find(arena, m1)).?.tip;
    const tip = try cat.edit(arena, m1, .{
        .name = "m1 GA",
        .due = .{ .set = .{ .year = 2026, .month = 12, .day = 1 } },
        .description = "All of it.",
        .message = "Rename\n\nFor the release.",
    }, .{});
    const raw = (try sim.readObject(arena, tip)).?;
    const c = try object.Commit.parse(arena, sim.objectFormat(), raw.data);
    try testing.expect(c.parents.len == 1 and c.parents[0].eql(before));
    const m = (try cat.find(arena, m1)).?;
    try testing.expectEqualStrings("m1 GA", m.name);
    try testing.expectEqualStrings("All of it.", m.description);
}

test "Catalog.choose" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(52);
    const cat = Catalog(GitSim).fromRepo(repo);

    const v1 = try cat.create(arena, .{ .name = "v1" }, .{});
    const v1_id = v1.id;
    // A name that is another milestone's ID prefix.
    const prefix = try arena.dupe(u8, v1_id[0..4]);
    const named = try cat.create(arena, .{ .name = prefix }, .{});

    // Names match by name only, never as an ID prefix.
    const by_name = (try cat.choose(arena, .{ .name = prefix })).ok;
    try testing.expectEqualStrings(named.id, by_name.id.?);
    // `id` takes the prefix.
    try testing.expectEqualStrings(v1_id, (try cat.choose(arena, .{ .id = prefix })).ok.id.?);

    // Plain text on an issue linked to the catalog drops the link.
    const linked_ref = try repo.create(
        arena,
        .{ .title = "Linked", .milestone = .linked(v1_id) },
        .{},
    );
    const linked = try repo.load(arena, .{
        .name = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{linked_ref.id}),
        .tip = linked_ref.tip,
    });
    const text = (try cat.choose(arena, .{ .name = "someday", .current = linked })).ok;
    try testing.expectEqualStrings("someday", text.text.?);
    try testing.expectEqual(fields_fmt.MilestoneMode.none, text.mode.?);
    try testing.expect(text.text_only);

    // Clearing stops inheriting through a parent given in the same write.
    const cleared = (try cat.choose(arena, .{ .name = "", .parent_given = true })).ok;
    try testing.expectEqual(fields_fmt.MilestoneMode.none, cleared.mode.?);
    try testing.expect((try cat.choose(arena, .{ .name = "" })).ok.mode == null);

    try testing.expect(
        (try cat.choose(arena, .{ .name = "v1", .id = prefix })).refused == .id_with_name,
    );
    try testing.expect(
        (try cat.choose(arena, .{ .mode = .explicit })).refused == .explicit_needs_id,
    );
    try testing.expect(
        (try cat.choose(arena, .{ .name = "v9", .mode = .explicit })).refused == .no_open_named,
    );

    _ = try cat.edit(arena, v1_id, .{ .status = .retired }, .{});
    try testing.expect((try cat.choose(arena, .{ .name = "v1" })).refused == .not_open);
    try testing.expect((try cat.choose(arena, .{ .id = "v1" })).refused == .retired_name);
}

test "names: a second milestone with a name an open or completed one has is refused" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, _, const repo = try fx.open(54);
    const cat = Catalog(GitSim).fromRepo(repo);
    const taken = error.MilestoneNameTaken;

    const a = try cat.create(arena, .{ .name = "v1" }, .{});
    try testing.expectError(taken, cat.create(arena, .{ .name = "v1" }, .{}));
    try testing.expectError(taken, cat.create(arena, .{ .name = "v1", .status = .completed }, .{}));
    // Byte for byte, as names are looked up.
    _ = try cat.create(arena, .{ .name = "V1" }, .{});
    const b = try cat.create(arena, .{ .name = "v2" }, .{});
    try testing.expectError(taken, cat.edit(arena, b.id, .{ .name = "v1" }, .{}));
    // Its own name, and edits that leave the name, are fine.
    _ = try cat.edit(arena, a.id, .{ .name = "v1", .description = "First." }, .{});
    // Completed still answers to its name.
    _ = try complete(cat, arena, a.id);
    try testing.expectError(taken, cat.create(arena, .{ .name = "v1" }, .{}));
    // Retired doesn't: the name is free, and a retired one may share it.
    _ = try cat.edit(arena, a.id, .{ .status = .retired }, .{});
    const again = try cat.create(arena, .{ .name = "v1" }, .{});
    _ = try cat.create(arena, .{ .name = "v1", .status = .retired }, .{});
    // Bringing the old one back would make two.
    try testing.expectError(taken, cat.edit(arena, a.id, .{ .status = .open }, .{}));
    try testing.expectError(taken, complete(cat, arena, a.id));
    _ = try cat.edit(arena, a.id, .{ .status = .open, .name = "v1 (old)" }, .{});
    // One that exists anyway (a mirror's, or two clones merged) can be
    // edited, completed and reopened; only a new name is checked.
    const dup = try cat.create(arena, .{ .name = "v1", .allow_taken_name = true }, .{});
    _ = try cat.edit(arena, dup.id, .{ .due = .{ .set = day("2027-01-01") } }, .{});
    _ = try complete(cat, arena, dup.id);
    _ = try cat.edit(arena, dup.id, .{ .status = .open }, .{});
    _ = try cat.edit(arena, again.id, .{ .name = "v1.0" }, .{});
    try testing.expectError(taken, cat.edit(arena, again.id, .{ .name = "v1" }, .{}));
}

test "Milestone: updated, author and when its status changed" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, _ = try fx.open(59);
    const cat = Catalog(GitSim).init(sim);
    const made = try cat.create(arena, .{ .name = "v1" }, .{});
    var m = (try cat.find(arena, made.id)).?;
    try testing.expect(m.status_changed == null);
    try testing.expectEqual(m.created, m.updated);
    try testing.expect(m.author.email.len > 0);
    _ = try cat.edit(arena, made.id, .{ .status = .completed }, .{});
    _ = try cat.edit(arena, made.id, .{ .description = "Shipped." }, .{});
    m = (try cat.find(arena, made.id)).?;
    try testing.expect(m.status_changed.? > m.created);
    try testing.expect(m.updated > m.status_changed.?);
}

test "milestone blockers: set, refused, ordered, and completing waits for them" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, _ = try fx.open(57);
    const cat = Catalog(GitSim).init(sim);

    const look = try cat.create(arena, .{ .name = "1 Look" }, .{});
    const pipe = try cat.create(arena, .{ .name = "2 Pipeline", .blocked_by = &.{look.id} }, .{});
    // Dated first by due date, then names: "Ship" is dated, yet after its blocker.
    const ship = try cat.create(arena, .{ .name = "Ship", .due = day("2026-01-01") }, .{});
    _ = try cat.edit(arena, ship.id, .{ .add_blocked_by = &.{ pipe.id, pipe.id } }, .{});
    try testing.expectEqualStrings(pipe.id, (try cat.find(arena, ship.id)).?.blocked_by[0]);
    try testing.expectEqual(@as(usize, 1), (try cat.find(arena, ship.id)).?.blocked_by.len);

    try testing.expect((try cat.find(arena, pipe.id)).?.blocked);
    try testing.expect(!(try cat.find(arena, look.id)).?.blocked);
    const all = try cat.list(arena);
    try testing.expect(all[2].blocked);
    try testing.expectEqualStrings("1 Look", all[0].name);
    try testing.expectEqualStrings("2 Pipeline", all[1].name);
    try testing.expectEqualStrings("Ship", all[2].name);

    try testing.expectError(error.BlocksItself, cat.edit(arena, look.id, .{
        .add_blocked_by = &.{look.id},
    }, .{}));
    try testing.expectError(error.BlockerCycle, cat.edit(arena, look.id, .{
        .add_blocked_by = &.{ship.id},
    }, .{}));
    const unknown = "00000000-0000-4000-8000-000000000000";
    try testing.expectError(error.ReferenceNotFound, cat.edit(arena, look.id, .{
        .add_blocked_by = &.{unknown},
    }, .{}));
    try testing.expectError(error.ReferenceNotFound, cat.create(arena, .{
        .name = "x",
        .blocked_by = &.{unknown},
    }, .{}));
    // Based on an older tip: refused, not applied on top.
    const old = (try cat.find(arena, pipe.id)).?.tip;
    _ = try cat.edit(arena, pipe.id, .{ .name = "2 Pipeline proven" }, .{});
    try testing.expectError(error.VersionMismatch, cat.edit(arena, pipe.id, .{
        .remove_blocked_by = &.{look.id},
        .expect = old,
    }, .{}));

    // Completing waits for the blockers; a retired one doesn't block.
    try testing.expectError(error.BlockedMilestone, complete(cat, arena, pipe.id));
    _ = try complete(cat, arena, look.id);
    _ = try complete(cat, arena, pipe.id);
    _ = try cat.edit(arena, pipe.id, .{ .status = .retired }, .{});
    _ = try complete(cat, arena, ship.id);

    _ = try cat.edit(arena, ship.id, .{ .remove_blocked_by = &.{pipe.id} }, .{});
    try testing.expectEqual(@as(usize, 0), (try cat.find(arena, ship.id)).?.blocked_by.len);
}

test "orderByBlockers keeps the order otherwise, and a loop as given" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base: Milestone = .{
        .id = "",
        .tip = undefined,
        .name = "",
        .description = "",
        .due = null,
        .status = .open,
        .created = 0,
        .conflicts = &.{},
    };
    var list = [_]Milestone{ base, base, base, base };
    for (&list, [_][]const u8{ "a", "b", "c", "d" }) |*m, id| m.id = id;
    list[0].blocked_by = &.{"c"}; // a after c
    list[1].blocked_by = &.{"d"}; // b and d: a loop
    list[3].blocked_by = &.{ "b", "gone" };
    const out = try orderByBlockers(arena, &list);
    var ids: [4][]const u8 = undefined;
    for (out, &ids) |m, *id| id.* = m.id;
    try testing.expectEqualDeep([4][]const u8{ "c", "a", "b", "d" }, ids);
}

test "milestone blockers merge as a set" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const origin: []const GitSim.World.ConfigEntry = &.{
        .{ .key = "remote.origin.url", .value = "sim:hub" },
    };
    var world: GitSim.World = .{ .seed = 58, .clones = &.{
        .{ .name = "alice", .config = origin },
        .{ .name = "bob", .config = origin },
        .{ .name = "hub" },
    } };
    const Sync = @import("sync.zig").Sync(GitSim);

    var a = try GitSim.init(arena, &world, 0);
    const x = try Catalog(GitSim).init(&a).create(arena, .{ .name = "x" }, .{});
    const y = try Catalog(GitSim).init(&a).create(arena, .{ .name = "y" }, .{});
    const z = try Catalog(GitSim).init(&a).create(arena, .{ .name = "z" }, .{});
    _ = try Sync.init(&a).sync(arena, "origin", .{});
    try a.commit();

    var bob = try GitSim.init(arena, &world, 1);
    _ = try Sync.init(&bob).sync(arena, "origin", .{});
    _ = try Catalog(GitSim).init(&bob).edit(arena, z.id, .{ .add_blocked_by = &.{y.id} }, .{});
    _ = try Sync.init(&bob).sync(arena, "origin", .{});
    try bob.commit();

    a = try GitSim.init(arena, &world, 0);
    _ = try Catalog(GitSim).init(&a).edit(arena, z.id, .{ .add_blocked_by = &.{x.id} }, .{});
    _ = try Sync.init(&a).sync(arena, "origin", .{});
    const m = (try Catalog(GitSim).init(&a).find(arena, z.id)).?;
    try testing.expectEqual(@as(usize, 2), m.blocked_by.len);
    try testing.expectEqual(@as(usize, 0), m.conflicts.len);
}

test "editBatch: issues and due dates together" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, _ = try fx.open(52);
    const cat = Catalog(GitSim).init(sim);
    const v1 = try cat.create(arena, .{ .name = "v1", .due = day("2026-12-01") }, .{});
    const issue = try cat.repo.create(arena, .{ .title = "Work" }, .{});
    const ref = try std.fmt.allocPrint(arena, "refs/issues/{s}", .{issue.id});

    _ = try cat.editBatch(arena, &.{
        .{ .ref_name = ref, .spec = .{ .due_date = .{ .set = day("2026-11-20") } } },
    }, &.{
        .{ .id = v1.id, .due = .{ .set = day("2026-12-15") }, .expect = v1.tip },
    }, .{});
    const m = (try cat.find(arena, v1.id)).?;
    try testing.expectEqual(@as(u8, 15), m.due.?.day);
    // Only a due date; a stale one writes nothing, the issue neither.
    const before = (try sim.resolveRef(ref)).?;
    try testing.expectError(error.VersionMismatch, cat.editBatch(arena, &.{
        .{ .ref_name = ref, .spec = .{ .due_date = .{ .set = day("2026-11-21") } } },
    }, &.{
        .{ .id = v1.id, .due = .clear, .expect = v1.tip },
    }, .{}));
    try testing.expect(before.eql((try sim.resolveRef(ref)).?));
    const cleared = try cat.editBatch(arena, &.{}, &.{.{ .id = v1.id, .due = .clear }}, .{});
    try testing.expect((try cat.find(arena, v1.id)).?.due == null);
    try testing.expect(
        cleared.milestones[0].eql(
            (try sim.resolveRef(try repo_mod.milestoneRefName(arena, v1.id))).?,
        ),
    );

    // Into the milestone and its new due date at once: the guard reads the
    // milestone the batch updates, which checks it.
    const moved = try cat.editBatch(arena, &.{
        .{ .ref_name = ref, .spec = .{ .milestone = .linked(v1.id) } },
    }, &.{
        .{ .id = v1.id, .due = .{ .set = day("2027-01-15") } },
    }, .{});
    try testing.expectEqual(@as(usize, 1), moved.issues.len);
    const linked = try cat.repo.load(arena, .{ .name = ref, .tip = moved.issues[0].tip });
    try testing.expectEqualStrings(v1.id, linked.milestone_id.?);
    const m_after = (try cat.find(arena, v1.id)).?;
    try testing.expect(m_after.tip.eql(moved.milestones[0]));
    try testing.expectEqual(@as(u16, 2027), m_after.due.?.year);

    // A milestone that is gone: not found, whether or not expected.
    const gone = "0f0f0f0f-0f0f-4f0f-8f0f-0f0f0f0f0f0f";
    try testing.expectError(
        error.ReferenceNotFound,
        cat.editBatch(arena, &.{}, &.{.{ .id = gone, .due = .clear }}, .{}),
    );
    try testing.expectError(error.DuplicateEdit, cat.editBatch(arena, &.{}, &.{
        .{ .id = v1.id, .due = .clear },
        .{ .id = v1.id, .due = .clear },
    }, .{}));
}

test "editBatch: a milestone deleted after a conflict is not found" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, _ = try fx.open(53);
    const cat = Catalog(GitSim).init(sim);
    const v1 = try cat.create(arena, .{ .name = "v1" }, .{});
    const name = try repo_mod.milestoneRefName(arena, v1.id);
    try sim.updateRefs(&.{.{ .name = name, .op = .{ .delete = v1.tip } }});
    const more: Catalog(
        GitSim,
    ).DueCommits = .{
        .catalog = cat,
        .dues = &.{.{ .id = v1.id, .due = .clear, .expect = v1.tip }},
        .tips = &.{},
    };
    try testing.expectError(error.ReferenceNotFound, more.moved());
}

fn day(text: []const u8) fields_fmt.Date {
    return fields_fmt.Date.parse(text).?;
}

test "WriteOptions: milestone writes and batches take a dry run and an author ID" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, _ = try fx.open(64);
    const cat = Catalog(GitSim).init(sim);
    const dry = try cat.create(arena, .{ .name = "v0" }, .{ .dry_run = true });
    try testing.expect(try cat.find(arena, dry.id) == null);

    const ada = "0c8d7a52-3f1e-4b6a-9d2c-5e4f3a2b1c0d";
    const v1 = try cat.create(arena, .{ .name = "v1" }, .{ .author_id = ada });
    const edited = try cat.edit(arena, v1.id, .{ .name = "v1.0" }, .{ .dry_run = true });
    try testing.expect(!edited.eql(v1.tip));
    try testing.expectEqualStrings("v1", (try cat.find(arena, v1.id)).?.name);

    const dues = [_]Catalog(GitSim).DueEdit{.{ .id = v1.id, .due = .{ .set = day("2027-01-15") } }};
    const batch = try cat.editBatch(arena, &.{}, &dues, .{ .dry_run = true });
    try testing.expect((try cat.find(arena, v1.id)).?.due == null);
    try testing.expect(try sim.readObject(arena, batch.milestones[0]) == null);
    const done = try cat.editBatch(arena, &.{}, &dues, .{ .author_id = ada });
    const obj = (try sim.readObject(arena, done.milestones[0])).?;
    try testing.expect(std.mem.find(u8, obj.data, ada) != null);
}

test "patches in guards: no parent, no sub-issue, no work of a milestone" {
    var fx: TestRepo = .{};
    defer fx.deinit();
    const arena, const sim, const repo = try fx.open(58);
    const cat = Catalog(GitSim).init(sim);
    const m = (try cat.create(arena, .{ .name = "m" }, .{})).id;
    const patch, const ref = try fx.issue(.{ .title = "Patch", .milestone = .linked(m) });
    _ = try fx.append(ref, "Make it a patch\n\nX-Kind: patch\n");
    const task, const task_ref = try fx.issue(.{ .title = "Task" });

    try testing.expectError(
        error.PatchInHierarchy,
        repo.edit(arena, ref, .{ .parent = .{ .set = task.id } }, .{}),
    );
    try testing.expectError(
        error.PatchInHierarchy,
        repo.edit(arena, task_ref, .{ .parent = .{ .set = patch.id } }, .{}),
    );
    try testing.expectError(
        error.PatchInHierarchy,
        repo.create(arena, .{ .title = "Sub", .parent = patch.id }, .{}),
    );
    // Another tool made it one anyway: it holds the patch up in nothing.
    _ = try fx.append(task_ref, try std.fmt.allocPrint(
        arena,
        "Move\n\nX-Parent: {s}\n",
        .{patch.id},
    ));
    _ = try repo.setState(arena, ref, .{ .state = .closed }, .{});
    _ = try repo.edit(arena, task_ref, .{ .title = "Still open" }, .{});
    _ = try repo.setState(arena, task_ref, .{ .state = .closed }, .{});
    _ = try repo.setState(arena, task_ref, .{ .state = .open }, .{});

    // Open, it doesn't stop its milestone, and opens in a completed one.
    _ = try repo.setState(arena, ref, .{ .state = .open }, .{});
    _ = try cat.edit(arena, m, .{ .status = .completed }, .{});
    _ = try repo.setState(arena, ref, .{ .state = .closed }, .{});
    _ = try repo.setState(arena, ref, .{ .state = .open }, .{});
    _ = try repo.setDeleted(arena, ref, .{ .deleted = true }, .{});
    _ = try repo.setDeleted(arena, ref, .{ .deleted = false }, .{});

    // Blockers work both ways.
    _ = try repo.edit(arena, ref, .{ .add_blocked_by = &.{task.id} }, .{});
    try testing.expectError(
        error.BlockerCycle,
        repo.edit(arena, task_ref, .{ .add_blocked_by = &.{patch.id} }, .{}),
    );
}
