//! The TUI's view of the repository: every issue, loaded at once, and the
//! writes. Generic over the backend so tests run on the simulator.
//!
//! A snapshot lives in its own arena and is replaced whole by `reload`,
//! which every write is followed by. Nothing outside may keep pointers
//! into it across a reload: views keep issue IDs (`Id`), not slices.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const issuez = @import("issuez");
const patch_detail = @import("patch_detail.zig");
const diff_view = @import("diff_view.zig");

const Issue = issuez.engine.Issue;
const Oid = issuez.engine.Oid;
const Projection = issuez.projection.Projection;
const Milestone = issuez.milestone.Milestone;
const core = issuez.format.core;

/// An issue ID kept across reloads.
pub const Id = issuez.store.Id;

pub const Snapshot = struct {
    /// Not deleted ones too; views leave those out.
    issues: []const Issue = &.{},
    proj: Projection,
    settings: issuez.Settings = .{},
    /// The catalog, by due date then name.
    milestones: []const Milestone = &.{},
    /// Against the remote syncs go to, from local refs.
    remote: RemoteState = .{},
    /// Your email, to tell which patches wait for you; empty when git
    /// doesn't know it.
    me: []const u8 = "",
    /// The forges' image URLs the mirrors downloaded, and the attachment
    /// each is (their states, `refs/issuez-mirror/*`): images in text that
    /// still links a forge show from here.
    image_urls: []const issuez.mirror.images.Known = &.{},

    pub fn find(s: *const Snapshot, id: []const u8) ?u32 {
        return s.proj.find(id);
    }

    pub fn isDone(s: *const Snapshot, i: u32) bool {
        return s.proj.isDone(i);
    }

    /// For the filters.
    pub fn source(s: *const Snapshot) issuez.filter.Source {
        return .{
            .proj = &s.proj,
            .unpushed = &s.remote.unpushed,
            .quarantined = &s.remote.quarantined,
        };
    }

    /// The issue whose ID starts with `prefix`. Deleted ones count only
    /// when no other matches.
    pub fn resolve(s: *const Snapshot, prefix: []const u8) Resolved {
        if (prefix.len == 0) return .none;
        var live: ?u32 = null;
        var live_count: u32 = 0;
        var deleted: ?u32 = null;
        var deleted_count: u32 = 0;
        for (s.issues, 0..) |issue, i| {
            if (!std.mem.startsWith(u8, issue.id, prefix)) continue;
            if (issue.deleted) {
                deleted_count += 1;
                deleted = @intCast(i);
            } else {
                live_count += 1;
                live = @intCast(i);
            }
        }
        if (live_count == 1) return .{ .one = live.? };
        if (live_count > 1 or deleted_count > 1) return .many;
        if (deleted_count == 1) return .{ .one = deleted.? };
        return .none;
    }

    pub const Resolved = union(enum) { none, many, one: u32 };

    /// The milestone's name, for an issue's effective milestone.
    /// A catalog milestone's position in `milestones`.
    pub fn findMilestone(s: *const Snapshot, id: []const u8) ?u32 {
        for (s.milestones, 0..) |m, n| if (std.mem.eql(u8, m.id, id)) return @intCast(n);
        return null;
    }

    pub fn milestoneName(s: *const Snapshot, i: u32) ?[]const u8 {
        if (s.proj.milestone[i]) |mid| {
            for (s.milestones) |m| if (std.mem.eql(u8, m.id, mid)) return m.name;
        }
        return s.issues[i].field("Milestone");
    }
};

pub const RemoteState = struct {
    remotes: []const []const u8 = &.{},
    /// The one syncs go to; null without remotes.
    name: ?[]const u8 = null,
    /// Not pushed yet, by ID: true when never pushed.
    unpushed: std.StringHashMapUnmanaged(bool) = .empty,
    quarantined: std.StringHashMapUnmanaged(void) = .empty,
    /// This clone sends through a forge instead of pushing
    /// (`issue.<remote>.send`): its repository, "octo/demo"; null when not.
    sends_to: ?[]const u8 = null,
    /// Sent there and not mirrored back yet, by ID.
    waiting: std.StringHashMapUnmanaged(void) = .empty,
    /// Why the remote, or what isn't pushed or is quarantined, couldn't
    /// be read; empty when all was.
    problem: []const u8 = "",

    pub fn isUnpushed(r: *const RemoteState, id: []const u8) bool {
        return r.unpushed.contains(id);
    }

    pub fn isQuarantined(r: *const RemoteState, id: []const u8) bool {
        return r.quarantined.contains(id);
    }
};

pub const NewPatch = struct {
    title: []const u8,
    /// The branch it comes from, or a commit: another may be checked out
    /// by the time it has a title.
    head: []const u8,
    /// Its commit's text below the subject.
    body: []const u8,
    base: []const u8,
};

/// What the create form asks for. References are full IDs.
pub const CreateInput = struct {
    title: []const u8,
    body: []const u8 = "",
    labels: []const []const u8 = &.{},
    assignee: ?[]const u8 = null,
    priority: ?core.Priority = null,
    workflow: ?[]const u8 = null,
    parent: ?[]const u8 = null,
    /// A catalog milestone's full ID.
    milestone_id: ?[]const u8 = null,
};

/// One issue's part of `editBatch`: a full ID.
pub const BatchItem = struct { id: []const u8, spec: issuez.engine.EditSpec };

/// A milestone's due date in `applyPlan`; empty clears it.
pub const DueItem = struct {
    id: []const u8,
    due: issuez.engine.EditSpec.DateEdit,
    expect: ?Oid = null,
};

/// Where an issue's milestone comes from.
pub const MilestoneLink = union(enum) {
    /// A catalog milestone, by full ID.
    id: []const u8,
    /// None, and sub-issues that inherit get none either.
    none,
    /// The parent's.
    inherit,
};

/// What a milestone edit changes; null leaves a part alone. `due` empty
/// clears it.
pub const MilestoneEdit = struct {
    name: ?[]const u8 = null,
    due: ?issuez.engine.EditSpec.DateEdit = null,
    description: ?[]const u8 = null,
    status: ?issuez.format.fields.MilestoneStatus = null,
    /// A milestone to reach first, or one that no longer blocks it.
    block: ?Id = null,
    unblock: ?Id = null,
    /// Null: the tip the snapshot shows.
    expect: ?Oid = null,
};

/// A new milestone. Strings are copied by the write.
pub const MilestoneInput = struct {
    name: []const u8,
    due: ?issuez.format.fields.Date = null,
    description: []const u8 = "",
};

pub fn Store(comptime B: type) type {
    const Repo = issuez.Repo(B);
    const Catalog = issuez.Catalog(B);

    return struct {
        const Self = @This();

        gpa: Allocator,
        backend: *B,
        /// Issues, milestones and settings, and their refresh.
        live: issuez.Store(B),
        /// The remote state, which `snap` adds to `live`'s snapshot.
        snap_arena: std.heap.ArenaAllocator,
        snap: Snapshot,
        /// For one write, reset after it.
        scratch: std.heap.ArenaAllocator,
        /// Bumped by every reload that worked, so views can tell.
        generation: u32 = 0,
        /// Sync records change the badge even when no issue tip moves.
        sync_refs: issuez.changes.RefState = .{},
        /// Why the reload after a write that worked failed, until taken.
        reload_error: ?anyerror = null,
        /// The remote picked for this session, over `sync.chooseRemote`.
        remote_buf: [256]u8 = undefined,
        remote_len: u16 = 0,
        /// The local rules check of a clone that sends through a forge,
        /// set again by every reload (git config may have changed).
        send_policy: issuez.mirror.sender.Policy(B) = .{ .emails = &.{} },
        send_email: [1][]const u8 = .{""},
        send_email_buf: [256]u8 = undefined,

        pub fn init(gpa: Allocator, backend: *B) Self {
            return .{
                .gpa = gpa,
                .backend = backend,
                .live = .init(gpa, backend),
                .snap_arena = .init(gpa),
                .snap = .{ .proj = .empty },
                .scratch = .init(gpa),
            };
        }

        pub fn deinit(self: *Self) void {
            self.live.deinit();
            self.snap_arena.deinit();
            self.scratch.deinit();
            self.* = undefined;
        }

        /// Its settings and backend, for writes the store doesn't make
        /// itself (the tests' imports).
        pub fn repo(self: *Self) Repo {
            return self.live.repo();
        }

        /// Brings the snapshot up to date: loads the issues that moved and
        /// reads the remote state again. On failure the old snapshot stays.
        pub fn reload(self: *Self) !void {
            var next: std.heap.ArenaAllocator = .init(self.gpa);
            errdefer next.deinit();
            const a = next.allocator();
            const sync_refs = try self.readSyncRefs(a);
            _ = try self.live.refresh();
            self.adopt(next, sync_refs);
            self.setPolicy();
        }

        /// With `issue.<remote>.send`: what the forge wouldn't take from
        /// you fails at once.
        fn setPolicy(self: *Self) void {
            self.live.policy = null;
            var tmp: std.heap.ArenaAllocator = .init(self.gpa);
            defer tmp.deinit();
            const a = tmp.allocator();
            const sender = issuez.mirror.sender;
            const remote = self.snap.remote.name orelse return;
            if (sender.configured(B, self.backend, a, remote) != true) return;
            const id = self.backend.identity(a) catch return;
            const email = id.author.email;
            if (email.len > self.send_email_buf.len) return;
            @memcpy(self.send_email_buf[0..email.len], email);
            self.send_email[0] = self.send_email_buf[0..email.len];
            self.send_policy = .{ .emails = &self.send_email };
            self.live.policy = self.send_policy.policy();
        }

        fn readSyncRefs(self: *Self, a: Allocator) !issuez.changes.RefState {
            return .{ .refs = try self.backend.listRefs(a, "refs/issuez-sync/") };
        }

        /// `live`'s snapshot with the remote state read into `next`.
        fn adopt(
            self: *Self,
            next: std.heap.ArenaAllocator,
            sync_refs: issuez.changes.RefState,
        ) void {
            var arena = next;
            const remote = self.readRemote(arena.allocator());
            const image_urls = self.readImageUrls(arena.allocator());
            const who = self.backend.identity(arena.allocator());
            const me = if (who) |id| id.author.email else |_| "";
            self.snap_arena.deinit();
            self.snap_arena = arena;
            const l = &self.live.snap;
            self.snap = .{
                .issues = l.issues,
                .proj = l.proj,
                .settings = l.settings,
                .milestones = l.milestones,
                .remote = remote,
                .image_urls = image_urls,
                .me = me,
            };
            self.sync_refs = sync_refs;
            self.generation +%= 1;
        }

        /// Every mirror's downloaded images. A state that can't be read
        /// adds none: its images show as captions.
        fn readImageUrls(self: *Self, a: Allocator) []const issuez.mirror.images.Known {
            const state = issuez.mirror.state;
            var out: std.ArrayList(issuez.mirror.images.Known) = .empty;
            const refs = self.backend.listRefs(a, state.ref_prefix) catch return &.{};
            for (refs) |r| {
                const name = r.name[state.ref_prefix.len..];
                var store = state.Store(B).init(self.backend, name) catch continue;
                const s = (store.load(a, null) catch continue) orelse continue;
                for (s.images.items) |m| {
                    out.append(a, .{ .uuid = m.uuid, .url = m.url }) catch return out.items;
                }
            }
            return out.items;
        }

        /// What is unpushed and quarantined, for the remote syncs go to.
        /// A failure here doesn't fail the reload: it's a hint, not the
        /// data. What was read stays, and the problem says what wasn't.
        fn readRemote(self: *Self, a: Allocator) RemoteState {
            var out: RemoteState = .{};
            out.remotes = self.backend.remoteNames(
                a,
            ) catch |e| return self.remoteProblem(a, out, "can't list the remotes", e);
            if (out.remotes.len == 0) return out;
            const chosen = self.remote_buf[0..self.remote_len];
            out.name = for (out.remotes) |n| {
                if (chosen.len > 0 and std.mem.eql(u8, n, chosen)) break n;
            } else blk: {
                const configured = self.backend.configGet(a, issuez.sync.remote_key) catch |e|
                    return self.remoteProblem(a, out, "git config issue.remote", e);
                break :blk issuez.sync.chooseRemote(out.remotes, configured) catch |e|
                    return self.remoteProblem(a, out, "git config issue.remote", e);
            };
            const name = out.name orelse return out;
            self.readCounts(a, name, &out) catch |e| {
                out.unpushed = .empty;
                out.quarantined = .empty;
                return self.remoteProblem(a, out, "can't tell what isn't pushed", e);
            };
            return out;
        }

        fn readCounts(self: *Self, a: Allocator, name: []const u8, out: *RemoteState) !void {
            const s = issuez.Sync(B).init(self.backend);
            const held = try s.heldBack(a, name);
            out.unpushed = held.unpushed;
            out.quarantined = held.quarantined;
            const sender = issuez.mirror.sender;
            if (sender.configured(B, self.backend, a, name) == true) {
                const cfg = issuez.repo_config.load(B, a, self.backend) catch null;
                const cfg_ptr: ?*const issuez.repo_config.RepoConfig = if (cfg) |*c| c else null;
                out.sends_to = if (sender.targetOf(B, self.backend, a, name, cfg_ptr)) |r|
                    try std.fmt.allocPrint(a, "{s}/{s}", .{ r.owner, r.name })
                else
                    name;
                const writes = self.live.repo();
                const key = try sender.remoteKeyOf(a, name);
                for (try sender.waiting(B, writes, a, key)) |w| try out.waiting.put(a, w.id, {});
            }
        }

        fn remoteProblem(
            self: *Self,
            a: Allocator,
            out: RemoteState,
            what: []const u8,
            err: anyerror,
        ) RemoteState {
            var with = out;
            var buf: [400]u8 = undefined;
            with.problem = std.fmt.allocPrint(
                a,
                "{s}: {s}",
                .{ what, self.describe(err, &buf) },
            ) catch what;
            return with;
        }

        /// The remote's URL, for showing; empty when unknown.
        pub fn remoteUrl(self: *Self, a: Allocator, name: []const u8) []const u8 {
            return (issuez.import.cli.remoteUrl(a, self.backend, name) catch "") orelse "";
        }

        /// Syncs go to `name` from now on, this session.
        pub fn chooseRemote(self: *Self, name: []const u8) !void {
            self.remote_len = @intCast(@min(name.len, self.remote_buf.len));
            @memcpy(self.remote_buf[0..self.remote_len], name[0..self.remote_len]);
            try self.reload();
        }

        /// A mirror of `.gitissuez`, as its state ref has it: a cron run's
        /// shows too.
        pub const MirrorInfo = struct {
            name: []const u8,
            url: []const u8,
            trusted: bool,
            /// Seconds since 1970; 0 for never.
            last_run: i64,
            /// Issues here that are there.
            linked: usize,
        };

        /// The mirrors `.gitissuez` names; none without one.
        pub fn mirrors(self: *Self, a: Allocator) ![]const MirrorInfo {
            const rc = issuez.repo_config;
            const cfg = (try rc.load(B, a, self.backend)) orelse return &.{};
            var out: std.ArrayList(MirrorInfo) = .empty;
            for (cfg.mirrors) |m| {
                const r = m.repository() catch null;
                var last: i64 = 0;
                if (issuez.mirror.state.Store(B).init(self.backend, m.name)) |store_v| {
                    var store_m = store_v;
                    if (store_m.load(a, null) catch null) |st| last = st.last_run;
                } else |_| {}
                const exporter = issuez.mirror.exporter;
                const linked = if (r) |there| exporter.linkedCount(there, self.snap.issues) else 0;
                try out.append(a, .{
                    .name = m.name,
                    .url = m.url,
                    .trusted = rc.trusted(B, a, self.backend, m) catch false,
                    .last_run = last,
                    .linked = linked,
                });
            }
            return out.items;
        }

        /// What a sync panel shows, read now from local refs.
        pub fn syncStatus(self: *Self, a: Allocator) !?issuez.sync.Status {
            const name = self.snap.remote.name orelse return null;
            return try issuez.Sync(B).init(self.backend).status(a, name);
        }

        /// A quarantined remote version: taken, or our own kept.
        pub fn resolve(self: *Self, id: []const u8, how: issuez.sync.Resolution) !void {
            const name = self.snap.remote.name orelse return error.UnknownRemote;
            _ = try issuez.Sync(B).init(self.backend).resolve(self.begin(), name, id, how);
            self.reloadAfterWrite();
        }

        /// What `reloadIfChanged` found.
        pub const Outside = struct {
            /// Issues created, changed or deleted.
            issues: u32 = 0,
            /// One of them.
            first: Id = .{},
            milestones: bool = false,
        };

        /// Reads issue and sync refs, and everything again if they moved
        /// since the last reload or git config may have changed.
        /// Null when it didn't reload.
        pub fn reloadIfChanged(self: *Self, settings: bool) !?Outside {
            var next: std.heap.ArenaAllocator = .init(self.gpa);
            errdefer next.deinit();
            const a = next.allocator();
            const sync_refs = try self.readSyncRefs(a);
            const changed = if (settings)
                try self.live.reproject()
            else
                try self.live.refresh();
            const d = changed orelse {
                if (self.sync_refs.eql(sync_refs)) {
                    next.deinit();
                    return null;
                }
                self.adopt(next, sync_refs);
                return .{};
            };
            var out: Outside = .{ .issues = @intCast(d.issues.len), .milestones = d.milestones };
            if (d.issues.len > 0) out.first = .of(d.issues[0]);
            self.adopt(next, sync_refs);
            return out;
        }

        fn begin(self: *Self) Allocator {
            _ = self.scratch.reset(.retain_capacity);
            return self.scratch.allocator();
        }

        fn refName(a: Allocator, id: []const u8) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(a, "{s}{s}", .{ issuez.engine.issue_ref_prefix, id });
        }

        /// The tip a write expects, so it fails instead of overwriting a
        /// change made meanwhile: `given` (what a dialog showed when it
        /// opened), else what the snapshot shows.
        fn expect(self: *Self, id: []const u8, given: ?Oid) ?Oid {
            if (given) |g| return g;
            const i = self.snap.find(id) orelse return null;
            return self.snap.issues[i].tip;
        }

        /// After a write that worked. A failed reload isn't the write's
        /// failure: it would keep the dialog open, and saving again would
        /// write twice. `takeReloadError` has it.
        fn reloadAfterWrite(self: *Self) void {
            self.reload() catch |e| {
                self.reload_error = e;
            };
        }

        pub fn takeReloadError(self: *Self) ?anyerror {
            defer self.reload_error = null;
            return self.reload_error;
        }

        /// Returns the new issue's ID.
        pub fn create(self: *Self, input: CreateInput) !Id {
            const a = self.begin();
            if (input.workflow) |w| try self.snap.settings.checkWorkflow(w);
            var people: []const issuez.format.fields.Assignee = &.{};
            if (input.assignee) |v| {
                const one = try a.alloc(issuez.format.fields.Assignee, 1);
                one[0] = issuez.format.fields.Assignee.parse(v) orelse return error.InvalidValue;
                people = one;
            }
            const created = try self.repo().create(a, .{
                .title = input.title,
                .body = input.body,
                .labels = input.labels,
                .assignees = people,
                .priority = input.priority,
                .workflow = input.workflow,
                .parent = input.parent,
                .milestone = if (input.milestone_id) |m| .linked(m) else null,
            }, .{});
            const id: Id = .of(created.id);
            self.reloadAfterWrite();
            return id;
        }

        /// Every write to an existing issue goes through here, then
        /// reloads. `u.edit.expect` null: what the snapshot shows.
        pub fn update(self: *Self, id: []const u8, u: issuez.Update) !issuez.Receipt {
            return self.write(self.begin(), id, u);
        }

        /// `update` in a scratch arena already begun.
        fn write(self: *Self, a: Allocator, id: []const u8, u_in: issuez.Update) !issuez.Receipt {
            var u = u_in;
            u.edit.expect = self.expect(id, u.edit.expect);
            const settings = self.snap.settings;
            if (u.edit.workflow) |w| if (w == .set) try settings.checkWorkflow(w.set);
            const receipt = try self.repo().update(a, id, u, .{});
            if (receipt.wrote) self.reloadAfterWrite();
            return receipt;
        }

        /// `spec.expect` null: what the snapshot shows.
        pub fn edit(self: *Self, id: []const u8, spec: issuez.engine.EditSpec) !void {
            _ = try self.update(id, .{ .edit = spec });
        }

        /// Links an open catalog milestone of that name, else writes the
        /// text, like `git issue edit --milestone`. Empty clears it.
        pub fn setMilestone(self: *Self, id: []const u8, name: []const u8, expected: ?Oid) !void {
            const a = self.begin();
            const i = self.snap.find(id) orelse return error.IssueDisappeared;
            const chosen = try Catalog.fromRepo(self.repo()).choose(a, .{
                .name = name,
                .current = self.snap.issues[i],
            });
            const c = switch (chosen) {
                .ok => |c| c,
                .refused => return error.InvalidMilestone,
            };
            _ = try self.write(a, id, .{ .edit = .{ .milestone = c.edit(), .expect = expected } });
        }

        /// Links the issue as `link` says, like `git issue edit
        /// --milestone-id`, `--no-milestone` and `--milestone-mode inherit`.
        pub fn setMilestoneLink(
            self: *Self,
            id: []const u8,
            link: MilestoneLink,
            expected: ?Oid,
        ) !void {
            const m: issuez.MilestoneEdit = switch (link) {
                .id => |mid| .linked(mid),
                .none => .{ .link = .none },
                .inherit => .{ .link = .inherit },
            };
            _ = try self.update(id, .{ .edit = .{ .milestone = m, .expect = expected } });
        }

        /// Every edit or none. `spec.expect` null: what the snapshot shows.
        pub fn editBatch(self: *Self, items: []const BatchItem) !void {
            const a = self.begin();
            const edits = try a.alloc(Repo.BatchEdit, items.len);
            for (items, edits) |it, *e| {
                var spec = it.spec;
                spec.expect = self.expect(it.id, spec.expect);
                if (spec.workflow) |w| if (w == .set) try self.snap.settings.checkWorkflow(w.set);
                e.* = .{ .ref_name = try refName(a, it.id), .spec = spec };
            }
            _ = try self.repo().editBatch(a, edits, .{});
            self.reloadAfterWrite();
        }

        /// `id` to `at` among `others`, its column's other issues in your
        /// order as shown, with `spec` in its own commit: keys only where
        /// needed, all or none, each expecting the tip shown.
        pub fn reorder(
            self: *Self,
            id: []const u8,
            others: []const Id,
            at: usize,
            spec_in: issuez.engine.EditSpec,
        ) !void {
            const a = self.begin();
            var spec = spec_in;
            spec.expect = self.expect(id, spec.expect);
            if (spec.workflow) |w| if (w == .set) try self.snap.settings.checkWorkflow(w.set);
            const column = try a.alloc(Repo.Reorder.Placed, others.len);
            for (others, column) |o, *c| {
                const i = self.snap.find(o.slice()) orelse return error.IssueDisappeared;
                const issue = self.snap.issues[i];
                c.* = .{
                    .ref_name = try refName(a, o.slice()),
                    .rank = issue.rank,
                    .expect = issue.tip,
                };
            }
            _ = try self.repo().reorder(a, .{
                .ref_name = try refName(a, id),
                .spec = spec,
                .column = column,
                .at = at,
            }, .{});
            self.reloadAfterWrite();
        }

        /// Issue edits and milestones' due dates, all or none.
        pub fn applyPlan(self: *Self, items: []const BatchItem, dues: []const DueItem) !void {
            const a = self.begin();
            const edits = try a.alloc(Repo.BatchEdit, items.len);
            for (items, edits) |it, *e| {
                var spec = it.spec;
                spec.expect = self.expect(it.id, spec.expect);
                e.* = .{ .ref_name = try refName(a, it.id), .spec = spec };
            }
            const due_edits = try a.alloc(Catalog.DueEdit, dues.len);
            for (dues, due_edits) |d, *e| e.* = .{ .id = d.id, .due = d.due, .expect = d.expect };
            _ = try Catalog.fromRepo(self.repo()).editBatch(a, edits, due_edits, .{});
            self.reloadAfterWrite();
        }

        /// Returns the new milestone's ID.
        pub fn createMilestone(self: *Self, input: MilestoneInput) !Id {
            const a = self.begin();
            const created = try Catalog.fromRepo(self.repo()).create(a, .{
                .name = input.name,
                .due = input.due,
                .description = input.description,
            }, .{});
            const id: Id = .of(created.id);
            self.reloadAfterWrite();
            return id;
        }

        pub fn editMilestone(self: *Self, id: []const u8, e: MilestoneEdit) !void {
            const a = self.begin();
            var expected = e.expect;
            if (expected == null) {
                if (self.snap.findMilestone(id)) |n| expected = self.snap.milestones[n].tip;
            }
            _ = try Catalog.fromRepo(self.repo()).edit(a, id, .{
                .name = e.name,
                .due = e.due,
                .description = e.description,
                .status = e.status,
                .add_blocked_by = if (e.block) |*b| &.{b.slice()} else &.{},
                .remove_blocked_by = if (e.unblock) |*b| &.{b.slice()} else &.{},
                .expect = expected,
            }, .{});
            self.reloadAfterWrite();
        }

        /// `expected` null: what the snapshot shows.
        pub fn setState(self: *Self, id: []const u8, state: core.State, expected: ?Oid) !void {
            _ = try self.update(id, .{ .edit = .{ .state = state, .expect = expected } });
        }

        pub fn comment(self: *Self, id: []const u8, text: []const u8) !void {
            _ = try self.update(id, .{ .edit = .{ .comment = text } });
        }

        fn patchRemote(self: *Self) ?[]const u8 {
            return self.snap.remote.name;
        }

        fn commitAuthor(self: *Self, a: Allocator, commit: Oid) !?[]const u8 {
            const patches = issuez.Patches(B).init(self.repo(), self.patchRemote());
            const c = (try patches.commitAt(a, commit)) orelse return null;
            return c.author.name;
        }

        /// What the snapshot doesn't have of a patch, into `out`.
        pub fn readPatch(
            self: *Self,
            a: Allocator,
            id: []const u8,
            rules: issuez.model.patch.Rules,
            out: *patch_detail.Info,
        ) !void {
            const i = self.snap.find(id) orelse return error.IssueDisappeared;
            if (self.snap.issues[i].patch) |p| if (p.latest()) |now| {
                out.author = try self.commitAuthor(a, now.head);
            };
            if (self.snap.isDone(i)) return;
            out.drafts = (try issuez.Drafts(B).init(self.repo()).list(a, id)).len;
            const pm = issuez.PatchMerge(B).init(self.repo(), self.patchRemote());
            out.merge = try pm.preview(a, id, .{ .base_or = rules });
        }

        /// Where `at` of a patch's revision is in the work tree now, in the
        /// scratch arena; null when that file isn't there.
        pub fn inWorkTree(
            self: *Self,
            at: diff_view.Where,
        ) !?struct { path: []const u8, line: u32 } {
            const a = self.begin();
            var code: issuez.code.Code(B) = .init(a, self.backend);
            const anchor = try code.anchor(at.revision, at.base, .{
                .path = at.path,
                .side = at.side,
                .lines = at.lines,
            });
            switch (try code.place(anchor, at.base, .work_tree)) {
                .at => |x| return .{ .path = x.path, .line = if (x.lines) |l| l.first else 1 },
                .outdated => {},
            }
            // Changed since: about there.
            const all = (try code.lines(null, at.path)) orelse return null;
            const was = if (at.lines) |l| l.first else 1;
            return .{ .path = at.path, .line = @min(was, @max(all.len, 1)) };
        }

        /// The tip of the drafts of the patch `id`, its full ID.
        pub fn draftsRef(self: *Self, id: []const u8) !?Oid {
            var buf: [512]u8 = undefined;
            var fixed: std.heap.FixedBufferAllocator = .init(&buf);
            return self.backend.resolveRef(
                try issuez.pins.draftRefName(fixed.allocator(), id),
            );
        }

        /// Kept in this clone until `review`. Its ID.
        pub fn draftComment(self: *Self, to: diff_view.Draft, text: []const u8) !Oid {
            const a = self.begin();
            const drafts = issuez.Drafts(B).init(self.repo());
            const id = to.id.slice();
            switch (to.on) {
                .edit => |oid| return drafts.edit(a, id, oid, text),
                .reply_to => |oid| return drafts.add(a, id, .{ .text = text, .reply_to = oid }),
                .place => |x| {
                    var code: issuez.code.Code(B) = .init(a, self.backend);
                    return drafts.add(a, id, .{
                        .text = text,
                        .anchor = try code.anchor(x.revision, x.base, .{
                            .path = x.path,
                            .side = x.side,
                            .lines = x.lines,
                        }),
                    });
                },
            }
        }

        pub fn dropDraft(self: *Self, id: []const u8, draft: Oid) !void {
            try issuez.Drafts(B).init(self.repo()).remove(self.begin(), id, draft);
        }

        /// The drafts and the verdict, at once; how many drafts there were.
        pub fn review(self: *Self, of: diff_view.Review, text: []const u8) !usize {
            const a = self.begin();
            const drafts = issuez.Drafts(B).init(self.repo());
            const n = (try drafts.list(a, of.id.slice())).len;
            const says = std.mem.trim(u8, text, " \t\r\n").len > 0;
            if (of.verdict == .comment and !says and n == 0) return error.EmptyComment;
            _ = try drafts.submit(a, of.id.slice(), .{
                .verdict = of.verdict,
                .revision = of.revision,
                .text = if (says) text else null,
            }, .{});
            self.reloadAfterWrite();
            return n;
        }

        pub const Proposed = union(enum) {
            /// The open patch of this branch into that base.
            known: Id,
            new: NewPatch,
        };

        /// What proposing the branch checked out would make. In the scratch
        /// arena.
        pub fn proposed(self: *Self, config: issuez.repo_config.Patches) !Proposed {
            const a = self.begin();
            const patches = issuez.Patches(B).init(self.repo(), self.patchRemote());
            const base = try patches.defaultBase(a, config);
            const p = try patches.propose(a, base, null);
            if (issuez.patches.openPatchOf(
                self.snap.issues,
                self.snap.settings.done_states,
                p,
            )) |known| return .{ .known = .of(known.id) };
            const says = try patches.describe(a, p.revision);
            return .{ .new = .{
                .title = if (says) |x| x.title else "",
                .body = if (says) |x| x.body else "",
                .base = base,
                .head = p.head orelse try p.revision.head.hexAlloc(a),
            } };
        }

        pub fn createPatch(self: *Self, new: NewPatch) !Id {
            const a = self.begin();
            const patches = issuez.Patches(B).init(self.repo(), self.patchRemote());
            const made = try self.repo().create(a, .{
                .title = new.title,
                .body = new.body,
                .patch = (try patches.propose(a, new.base, new.head)).spec(),
            }, .{});
            const id: Id = .of(made.id);
            self.reloadAfterWrite();
            return id;
        }

        /// The number of the revision recorded; null without new commits.
        pub fn updatePatch(self: *Self, id: []const u8) !?u32 {
            const a = self.begin();
            const patches = issuez.Patches(B).init(self.repo(), self.patchRemote());
            if (!(try patches.update(a, id, .{}, .{})).wrote) return null;
            self.reloadAfterWrite();
            const p = self.snap.issues[self.snap.find(id) orelse return null].patch orelse
                return null;
            return p.numberOf((p.latest() orelse return null).head);
        }

        /// Where the work tree is now, for the status line.
        pub fn checkoutPatch(self: *Self, id: []const u8) ![]const u8 {
            const a = self.begin();
            const patches = issuez.Patches(B).init(self.repo(), self.patchRemote());
            const at = try patches.checkout(a, id, null, false);
            if (at.branch) |b| return b;
            const hex = at.commit.hex();
            return a.dupe(u8, hex.short());
        }

        pub fn reply(self: *Self, id: []const u8, to: Oid, text: []const u8) !void {
            _ = try self.update(id, .{ .edit = .{
                .comment = text,
                .about = .{ .reply_to = to },
            } });
        }

        pub fn resolveThread(self: *Self, id: []const u8, comment_oid: Oid, resolved: bool) !void {
            _ = try self.update(id, .{ .comment_event = .{
                .target = comment_oid,
                .event = if (resolved) .resolve else .unresolve,
            } });
        }

        /// What a patch changes, with its threads and your drafts.
        pub fn readDiff(
            self: *Self,
            a: Allocator,
            id: []const u8,
            ask: diff_view.Ask,
        ) !diff_view.Data {
            const drafts_ref = try self.draftsRef(id);
            const read = try issuez.Drafts(B).init(self.repo()).preview(a, id);
            const p = &(read.issue.patch orelse return error.NotAPatch);
            const revision = if (ask.revision) |r|
                p.revision(r) orelse return error.NoSuchRevision
            else
                p.latest() orelse return error.NoSuchRevision;
            var out: diff_view.Data = .{
                .issue = read.issue,
                .drafts = read.drafts,
                .drafts_ref = drafts_ref,
                .revision = revision,
            };
            const authors = try a.alloc(?[]const u8, p.revisions.len);
            for (p.revisions, authors) |r, *name| name.* = try self.commitAuthor(a, r.head);
            out.authors = authors;
            const ps = issuez.Patches(B).init(self.repo(), self.patchRemote());
            if (try ps.commitAt(a, revision.head) == null) return error.NoSuchCommit;
            if (ask.since) |s| {
                const old = p.revision(s) orelse return error.NoSuchRevision;
                if (try ps.commitAt(a, old.head) == null) return error.NoSuchCommit;
                out.range = try self.backend.rangeDiff(a, .{
                    .base = old.base orelse return error.UnrelatedHistories,
                    .head = old.head,
                }, .{
                    .base = revision.base orelse return error.UnrelatedHistories,
                    .head = revision.head,
                });
                return out;
            }
            out.diff = try self.backend.diffCommits(a, revision.base, revision.head, .{});
            var code: issuez.code.Code(B) = .init(a, self.backend);
            var live: std.ArrayList(issuez.code.PlacedThread) = .empty;
            for (try code.threads(&out.issue, .{ .revision = .{
                .head = revision.head,
                .base = revision.base,
            } }, null)) |t| if (t.thread.isLive(&out.issue)) try live.append(a, t);
            out.threads = live.items;
            return out;
        }

        /// What went wrong, for the status line, in `buf`.
        pub fn describe(self: *Self, err: anyerror, buf: []u8) []const u8 {
            var w: std.Io.Writer = .fixed(buf);
            switch (err) {
                error.InvalidDoneStates => w.print(
                    "git config issue.doneStates is invalid: " ++ issuez.settings.done_states_rule,
                    .{},
                ) catch {},
                error.InvalidMilestone => w.writeAll(
                    "no single open milestone has that name (see `git issue milestone ls`)",
                ) catch {},
                error.UnknownWorkflowState => w.print("not one of the workflow states ({s})", .{
                    std.mem.join(self.begin(), ", ", self.snap.settings.workflow_states) catch "",
                }) catch {},
                error.NotAllowedHere => if (self.send_policy.last) |r| w.print(
                    "the forge this clone sends to wouldn't take that from you: {s} ({s}); " ++
                        "git issue with --local writes it here only",
                    .{ r.why, r.key },
                ) catch {} else w.writeAll(issuez.errors.describe(err) orelse "refused") catch {},
                error.VersionMismatch => w.writeAll(
                    "it changed meanwhile; reloaded, try again",
                ) catch {},
                else => {
                    w.print(
                        "{f}",
                        .{issuez.errors.Description{ .err = err, .limits = .{} }},
                    ) catch {};
                    if (issuez.errors.gitDetail(self.backend, err)) |d| w.print(
                        ": {s}",
                        .{d},
                    ) catch {};
                },
            }
            return w.buffered();
        }
    };
}

const testing = std.testing;
const GitSim = issuez.backend.GitSim;

test "create, edit, comment and close through the store" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var world: GitSim.World = .{ .clones = &.{.{ .name = "local" }} };
    var sim = try GitSim.init(arena_state.allocator(), &world, 0);

    var store: Store(GitSim) = .init(testing.allocator, &sim);
    defer store.deinit();
    try store.reload();
    try testing.expectEqual(@as(usize, 0), store.snap.issues.len);

    const parent = try store.create(.{ .title = "Parent", .priority = .high });
    const child = try store.create(
        .{ .title = "Child", .parent = parent.slice(), .workflow = "ready" },
    );
    try testing.expectEqual(@as(usize, 2), store.snap.issues.len);
    const pi = store.snap.find(parent.slice()).?;
    const ci = store.snap.find(child.slice()).?;
    try testing.expectEqual(@as(usize, 1), store.snap.proj.children[pi].len);
    try testing.expectEqual(ci, store.snap.proj.children[pi][0]);

    try store.edit(child.slice(), .{ .title = "Child, renamed", .add_labels = &.{"ui"} });
    try store.comment(child.slice(), "Looks good.");
    try store.setState(child.slice(), .closed, null);
    const c = store.snap.issues[store.snap.find(child.slice()).?];
    try testing.expectEqualStrings("Child, renamed", c.title);
    try testing.expect(store.snap.isDone(store.snap.find(child.slice()).?));

    var buf: [256]u8 = undefined;
    try testing.expectError(
        error.UnknownWorkflowState,
        store.create(.{ .title = "x", .workflow = "nope" }),
    );
    try testing.expect(
        std.mem.startsWith(u8, store.describe(error.UnknownWorkflowState, &buf), "not one of"),
    );
}

test "reloadIfChanged: only when the refs moved" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var world: GitSim.World = .{ .clones = &.{.{ .name = "local" }} };
    var sim = try GitSim.init(arena, &world, 0);

    var store: Store(GitSim) = .init(testing.allocator, &sim);
    defer store.deinit();
    try store.reload();
    try testing.expectEqual(@as(?Store(GitSim).Outside, null), try store.reloadIfChanged(false));

    // Our own writes reload already.
    const mine = try store.create(.{ .title = "Mine" });
    try testing.expectEqual(@as(?Store(GitSim).Outside, null), try store.reloadIfChanged(false));

    // Another process's.
    const theirs = try issuez.Repo(GitSim).init(&sim).create(arena, .{ .title = "Theirs" }, .{});
    const generation = store.generation;
    const out = (try store.reloadIfChanged(false)).?;
    try testing.expectEqual(@as(u32, 1), out.issues);
    try testing.expect(out.first.eql(theirs.id));
    try testing.expect(store.generation != generation);
    try testing.expectEqual(@as(usize, 2), store.snap.issues.len);
    try testing.expect(store.snap.find(mine.slice()) != null);

    // Settings reload whatever the refs say.
    try testing.expectEqual(@as(u32, 0), (try store.reloadIfChanged(true)).?.issues);
}
