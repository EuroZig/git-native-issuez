//! A forge in memory, for the export's and the mirror's tests and the
//! simulation: issues and pull requests share numbers, every write moves
//! `updated`, labels and milestones are made on first use, logins that
//! aren't collaborators are refused, and any call can fail, before its
//! effect or after it (as a crash between the forge's answer and our
//! record would).

const FakeForge = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const contract = @import("contract.zig");

pub const Error = contract.SourceError;

gpa: Allocator,
repo: contract.Repository = .{
    .forge = .forgejo,
    .host = "codeberg.org",
    .owner = "acme",
    .name = "app",
},
account: contract.User = .{ .login = "mirror-bot", .id = 900, .name = "Mirror Bot" },
/// `me` is refused: a Forgejo token limited to the repository, which
/// can't read its own account.
me_refused: bool = false,
/// Deleting an issue is refused (403): Forgejo and Gitea delete for
/// repository admins only.
delete_forbidden: bool = false,
/// Who may be assigned.
collaborators: []const []const u8 = &.{ "ada", "bob", "mirror-bot" },
/// Profiles with a public email, by login: `user` gives it.
emails: []const [2][]const u8 = &.{},
/// Seconds; every write moves it on.
clock: i64 = 1_700_000_000,
next_number: u64 = 1,
next_id: u64 = 1000,
list: std.ArrayList(Issue) = .empty,
/// Milestones made by hand, by `createMilestone`, or on first use.
ms: std.ArrayList(contract.Milestone) = .empty,
page_size: u32 = 2,
/// Fail the call with this index, before or after its effect.
fail_at: ?Failure = null,
calls: u32 = 0,
writes: u32 = 0,
/// Listing pages read (`issues`).
listed: u32 = 0,
/// Issues whose comments, or timeline, were read.
comment_reads: u32 = 0,
timeline_reads: u32 = 0,
/// GitHub can't delete issues through its REST API.
can_delete: bool = true,
private: bool = false,
/// GitHub has sub-issues; Forgejo doesn't.
sub_issues: bool = true,
/// Its relation endpoints answer 502 (a proxy before a forge down).
links_down: bool = false,
/// Sub-issues a parent takes (GitHub: 100); null: any.
max_kids: ?usize = null,
/// GitHub Enterprise Server before `duplicate` was a close's reason.
no_duplicate_reason: bool = false,
/// A comment whose body has this answers 502 (a forge's hiccup).
fail_comment: ?[]const u8 = null,
/// Comment bodies it takes (GitHub: 65536 characters); null: any.
max_body: ?usize = null,
/// Uploads it takes, in bytes; null: any.
max_upload: ?usize = null,
/// A reaction the instance doesn't allow (Forgejo's `[ui] REACTIONS`):
/// adding it answers 403.
refused_reaction: ?[]const u8 = null,
/// A milestone title it refuses (422).
refused_milestone: ?[]const u8 = null,
/// Writes to this issue answer 403: its author blocked the account
/// (Forgejo), say.
forbidden: ?u64 = null,
/// Writes to every issue answer 403 with these words: a token that can't
/// write issues, say.
forbidden_all: ?[]const u8 = null,
/// GitHub says who edited (GraphQL); Forgejo doesn't.
says_editors: bool = false,
/// Forgejo takes image uploads; GitHub's API doesn't.
uploads: bool = true,
/// Images it hosts, by URL.
hosted: std.ArrayList([2][]const u8) = .empty,
uploaded: u32 = 0,
downloaded: u32 = 0,
/// Migrated from this repository (a URL), numbers kept.
original_url: ?[]const u8 = null,
/// Commit messages by ID, for closes by commit.
commits: []const [2][]const u8 = &.{},
last_problem: []const u8 = "",

pub const Failure = struct { call: u32, err: Error, after: bool = false };

pub const Issue = struct {
    number: u64,
    id: u64,
    pull_request: bool = false,
    deleted: bool = false,
    title: []const u8,
    body: []const u8,
    author: []const u8,
    state: contract.State = .open,
    state_reason: ?contract.StateReason = null,
    labels: []const []const u8 = &.{},
    assignees: []const []const u8 = &.{},
    milestone: ?[]const u8 = null,
    /// Who last edited the body there, if the forge says.
    editor: ?[]const u8 = null,
    created: i64,
    updated: i64,
    closed: ?i64 = null,
    comments: std.ArrayList(Comment) = .empty,
    events: std.ArrayList(contract.Event) = .empty,
    reactions: std.ArrayList(FakeReaction) = .empty,
    blockers: std.ArrayList(u64) = .empty,
    kids: std.ArrayList(u64) = .empty,
    locked: bool = false,
    lock_reason: ?[]const u8 = null,
    /// In another repository now: a transfer.
    moved_to: ?[]const u8 = null,
};

pub const FakeReaction = struct { comment: ?u64, content: []const u8, login: []const u8 };

pub const Comment = struct {
    id: u64,
    author: []const u8,
    body: []const u8,
    created: i64,
    updated: i64,
    deleted: bool = false,
    editor: ?[]const u8 = null,
    /// Hidden by a moderator (GitHub's minimized).
    hidden: bool = false,
};

pub fn init(gpa: Allocator) FakeForge {
    return .{ .gpa = gpa };
}

/// Everything is in `gpa`'s arena: pass an arena.
pub fn deinit(f: *FakeForge) void {
    f.* = undefined;
}

pub fn tick(f: *FakeForge) i64 {
    f.clock += 1;
    return f.clock;
}

/// Runs before a call's effect; `after` runs after it.
fn before(f: *FakeForge) Error!u32 {
    const n = f.calls;
    f.calls += 1;
    if (f.fail_at) |x| if (x.call == n and !x.after) {
        f.last_problem = "injected failure";
        return x.err;
    };
    return n;
}

fn after(f: *FakeForge, n: u32) Error!void {
    if (f.fail_at) |x| if (x.call == n and x.after) {
        f.last_problem = "injected failure after the effect";
        return x.err;
    };
}

fn find(f: *FakeForge, number: u64) ?*Issue {
    for (f.list.items) |*i| if (i.number == number and !i.deleted) return i;
    return null;
}

/// GitHub's limits: an issue's body 65536 characters, a comment 262144
/// bytes (422).
fn fits(f: *FakeForge, body: []const u8, comment: bool) Error!void {
    if (f.repo.forge != .github) return;
    var chars: usize = 0;
    for (body) |b| chars += @intFromBool(b & 0xC0 != 0x80);
    if (if (comment) body.len <= 262144 else chars <= 65536) return;
    f.last_problem = "body is too long";
    return error.Rejected;
}

fn linksUp(f: *FakeForge) Error!void {
    if (!f.links_down) return;
    f.last_problem = "answered 502";
    return error.BadResponse;
}

fn mayWrite(f: *FakeForge, number: u64) Error!void {
    // Transferred: GitHub's redirect, a BadResponse to a write (a renamed
    // repository's looks the same, so it can't mean gone).
    if (f.find(number)) |i| if (i.moved_to != null) {
        f.last_problem = "answered 301";
        return error.BadResponse;
    };
    if (f.forbidden_all) |words| {
        f.last_problem = words;
        return error.Forbidden;
    }
    if (f.forbidden != number) return;
    f.last_problem = "blocked by the issue's author";
    return error.Forbidden;
}

fn notFound(f: *FakeForge) Error {
    f.last_problem = "not found";
    return error.NotFound;
}

/// GitHub's label names ignore case: one it has keeps its spelling.
fn labelsAs(f: *FakeForge, names: []const []const u8) Allocator.Error![]const []const u8 {
    if (f.repo.forge != .github) return f.dupeList(names);
    var out: std.ArrayList([]const u8) = .empty;
    each: for (names) |name| {
        // One of names alike: the first.
        for (out.items) |o| if (std.ascii.eqlIgnoreCase(o, name)) continue :each;
        var spelled = try f.gpa.dupe(u8, name);
        for (f.list.items) |i| for (i.labels) |have| {
            if (std.ascii.eqlIgnoreCase(have, name)) spelled = @constCast(have);
        };
        try out.append(f.gpa, spelled);
    }
    return out.items;
}

fn dupeList(f: *FakeForge, l: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try f.gpa.alloc([]const u8, l.len);
    for (l, out) |x, *o| o.* = try f.gpa.dupe(u8, x);
    return out;
}

fn checkAssignees(f: *FakeForge, logins: []const []const u8) Error!void {
    for (logins) |l| {
        for (f.collaborators) |c| {
            if (std.mem.eql(u8, c, l)) break;
        } else {
            f.last_problem = "assignee is not a collaborator";
            return error.Rejected;
        }
    }
}

// --- What people do on the forge, for tests: no failures, no checks.

pub fn addPull(f: *FakeForge, title: []const u8) Allocator.Error!u64 {
    const now = f.tick();
    const n = f.next_number;
    f.next_number += 1;
    f.next_id += 1;
    try f.list.append(f.gpa, .{
        .number = n,
        .id = f.next_id,
        .pull_request = true,
        .title = title,
        .body = "",
        .author = "ada",
        .created = now,
        .updated = now,
    });
    return n;
}

pub fn get(f: *FakeForge, number: u64) ?*Issue {
    return f.find(number);
}

/// The issues that aren't pull requests or deleted.
pub fn count(f: *const FakeForge) usize {
    var n: usize = 0;
    for (f.list.items) |i| n += @intFromBool(!i.pull_request and !i.deleted);
    return n;
}

// --- The source contract.

pub fn repository(self: *const FakeForge) contract.Repository {
    return self.repo;
}

pub fn problem(self: *const FakeForge) []const u8 {
    return self.last_problem;
}

pub fn check(self: *FakeForge, arena: Allocator) Error!void {
    _ = arena;
    _ = try self.before();
}

fn time(s: i64) contract.Time {
    return .{ .seconds = s };
}

fn reactionsOn(i: Issue, comment: ?u64) u32 {
    var n: u32 = 0;
    for (i.reactions.items) |r| n += @intFromBool(r.comment == comment);
    return n;
}

fn named(login: []const u8) contract.User {
    return .{ .login = login };
}

fn toIssue(self: *FakeForge, arena: Allocator, i: Issue) Allocator.Error!contract.Issue {
    const assignees = try arena.alloc(contract.User, i.assignees.len);
    for (i.assignees, assignees) |a, *o| o.* = named(a);
    var live: u32 = 0;
    for (i.comments.items) |c| live += @intFromBool(!c.deleted);
    return .{
        .number = i.number,
        .title = i.title,
        .body = i.body,
        .state = i.state,
        .state_reason = i.state_reason,
        .author = named(i.author),
        .created = time(i.created),
        .updated = time(i.updated),
        .closed = if (i.closed) |c| time(c) else null,
        .labels = i.labels,
        .assignees = assignees,
        .milestone = i.milestone,
        .pull_request = i.pull_request,
        .comments = live,
        .reactions = reactionsOn(i, null),
        .relations = if (self.sub_issues)
            @intCast(i.blockers.items.len + i.kids.items.len)
        else
            null,
        .repo_path = i.moved_to orelse try std.fmt.allocPrint(arena, "{s}/{s}", .{
            self.repo.owner, self.repo.name,
        }),
        .id = i.id,
        .locked = i.locked,
        .lock_reason = i.lock_reason,
    };
}

pub fn hidden(self: *FakeForge, arena: Allocator) Error![]const contract.Hidden {
    _ = try self.before();
    var out: std.ArrayList(contract.Hidden) = .empty;
    for (self.list.items) |i| for (i.comments.items) |c| {
        if (c.hidden and !c.deleted and !i.deleted) {
            try out.append(arena, .{ .number = i.number, .comment = c.id, .reason = "spam" });
        }
    };
    return out.items;
}

pub fn lock(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    on: bool,
    reason: ?[]const u8,
) Error!void {
    _ = arena;
    const call = try self.before();
    const i = self.find(number) orelse return self.notFound();
    i.locked = on;
    i.lock_reason = if (on) if (reason) |r| try self.gpa.dupe(u8, r) else null else null;
    i.updated = self.tick();
    self.writes += 1;
    try self.after(call);
}

pub fn issues(self: *FakeForge, arena: Allocator, q: contract.Query) Error!contract.IssuePage {
    _ = try self.before();
    self.listed += 1;
    var all: std.ArrayList(contract.Issue) = .empty;
    for (self.list.items) |i| {
        // Transferred away: in the other repository's listing.
        if (i.deleted or i.moved_to != null) continue;
        if (q.since) |t| if (i.updated < t) continue;
        const keep = switch (q.state) {
            .all => true,
            .open => i.state == .open,
            .closed => i.state == .closed,
        };
        if (keep) try all.append(arena, try self.toIssue(arena, i));
    }
    const page: usize = if (q.cursor) |c| std.fmt.parseInt(usize, c, 10) catch
        return error.BadResponse else 1;
    const start = @min(all.items.len, (page - 1) * self.page_size);
    const end = @min(all.items.len, start + self.page_size);
    return .{
        .issues = all.items[start..end],
        .next = if (end < all.items.len)
            try std.fmt.allocPrint(arena, "{d}", .{page + 1})
        else
            null,
    };
}

pub fn issue(self: *FakeForge, arena: Allocator, number: u64) Error!contract.Issue {
    _ = try self.before();
    const i = self.find(number) orelse return self.notFound();
    return self.toIssue(arena, i.*);
}

pub fn comments(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
) Error![]const contract.Comment {
    _ = try self.before();
    self.comment_reads += 1;
    const i = self.find(number) orelse return self.notFound();
    var out: std.ArrayList(contract.Comment) = .empty;
    for (i.comments.items) |c| if (!c.deleted) try out.append(arena, .{
        .id = c.id,
        .author = named(c.author),
        .body = c.body,
        .created = time(c.created),
        .updated = time(c.updated),
        .reactions = reactionsOn(i.*, c.id),
    });
    return out.items;
}

pub fn user(self: *FakeForge, arena: Allocator, login: []const u8) Error!?contract.User {
    _ = arena;
    _ = try self.before();
    var u = named(login);
    for (self.emails) |e| if (std.mem.eql(u8, e[0], login)) {
        u.email = e[1];
    };
    return u;
}

// --- The forge contract.

pub fn commitMessage(self: *FakeForge, arena: Allocator, sha: []const u8) Error!?[]const u8 {
    _ = arena;
    _ = try self.before();
    for (self.commits) |c| if (std.mem.eql(u8, c[0], sha)) return c[1];
    return null;
}

pub fn reactions(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    comment: ?u64,
) Error![]const contract.Reaction {
    _ = try self.before();
    const i = self.find(number) orelse return self.notFound();
    if (!hasComment(i, comment)) return self.notFound();
    var out: std.ArrayList(contract.Reaction) = .empty;
    for (i.reactions.items) |r| if (r.comment == comment) try out.append(arena, .{
        .content = r.content,
        .user = named(r.login),
    });
    return out.items;
}

/// The issue's own (null), or a comment it has.
fn hasComment(i: *const Issue, comment: ?u64) bool {
    const id = comment orelse return true;
    for (i.comments.items) |c| if (c.id == id and !c.deleted) return true;
    return false;
}

/// A reaction by `login`, as the forge's UI makes one.
pub fn reactBy(
    f: *FakeForge,
    number: u64,
    comment: ?u64,
    login: []const u8,
    content: []const u8,
) !void {
    const i = f.find(number) orelse return error.NotFound;
    try i.reactions.append(f.gpa, .{ .comment = comment, .content = content, .login = login });
}

pub fn react(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    comment: ?u64,
    content: []const u8,
) Error!void {
    _ = arena;
    const call = try self.before();
    const i = self.find(number) orelse return self.notFound();
    if (!hasComment(i, comment)) return self.notFound();
    try self.mayWrite(number);
    if (self.refused_reaction) |x| if (std.mem.eql(u8, x, content)) {
        self.last_problem = "'reaction' is not an allowed reaction";
        return error.Forbidden;
    };
    // GitHub: done; Forgejo answers one it has with 500.
    for (i.reactions.items) |r| if (r.comment == comment and std.mem.eql(u8, r.content, content) and
        std.mem.eql(u8, r.login, self.account.login))
    {
        if (self.repo.forge == .github) return;
        self.last_problem = "";
        return error.BadResponse;
    };
    try i.reactions.append(self.gpa, .{
        .comment = comment,
        .content = try self.gpa.dupe(u8, content),
        .login = self.account.login,
    });
    self.writes += 1;
    try self.after(call);
}

pub fn unreact(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    comment: ?u64,
    content: []const u8,
) Error!void {
    _ = arena;
    const call = try self.before();
    const i = self.find(number) orelse return self.notFound();
    for (i.reactions.items, 0..) |r, k| if (r.comment == comment and
        std.mem.eql(u8, r.content, content) and std.mem.eql(u8, r.login, self.account.login))
    {
        _ = i.reactions.orderedRemove(k);
        self.writes += 1;
        break;
    };
    try self.after(call);
}

pub fn editors(self: *FakeForge, arena: Allocator, number: u64) Error!?[]const contract.Editor {
    _ = try self.before();
    if (!self.says_editors) return null;
    const i = self.find(number) orelse return self.notFound();
    var out: std.ArrayList(contract.Editor) = .empty;
    if (i.editor) |e| try out.append(arena, .{ .user = named(e) });
    for (i.comments.items) |c| if (c.editor) |e| {
        try out.append(arena, .{ .comment = c.id, .user = named(e) });
    };
    return out.items;
}

/// An image someone put there by hand: its URL.
pub fn host(self: *FakeForge, data: []const u8) ![]const u8 {
    const url = try std.fmt.allocPrint(self.gpa, "https://{s}/attachments/{d}", .{
        self.repo.host, self.hosted.items.len + 1,
    });
    try self.hosted.append(self.gpa, .{ url, try self.gpa.dupe(u8, data) });
    return url;
}

pub fn uploadImage(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    image: contract.Image,
) Error!?[]const u8 {
    _ = arena;
    const call = try self.before();
    if (!self.uploads) return null;
    _ = self.find(number) orelse return self.notFound();
    // Forgejo allows attachment types by their extension.
    const too_big = if (self.max_upload) |m| image.data.len > m else false;
    if (std.fs.path.extension(image.name).len == 0 or too_big) {
        self.last_problem = "file type or size not allowed";
        return error.Rejected;
    }
    const url = try self.host(image.data);
    self.uploaded += 1;
    self.writes += 1;
    try self.after(call);
    return url;
}

pub fn download(self: *FakeForge, arena: Allocator, url: []const u8, max: u64) Error![]const u8 {
    _ = try self.before();
    for (self.hosted.items) |h| if (std.mem.eql(u8, h[0], url)) {
        if (h[1].len > max) return error.Rejected;
        self.downloaded += 1;
        return arena.dupe(u8, h[1]);
    };
    return self.notFound();
}

fn useMilestone(self: *FakeForge, title: []const u8) Allocator.Error![]const u8 {
    for (self.ms.items) |m| if (std.mem.eql(u8, m.title, title)) return m.title;
    const t = try self.gpa.dupe(u8, title);
    try self.ms.append(self.gpa, .{ .id = self.next_id, .title = t, .updated = self.clock });
    self.next_id += 1;
    return t;
}

pub fn milestones(self: *FakeForge, arena: Allocator) Error![]const contract.Milestone {
    _ = try self.before();
    return arena.dupe(contract.Milestone, self.ms.items);
}

pub fn milestoneBy(self: *FakeForge, title: []const u8) ?*contract.Milestone {
    for (self.ms.items) |*m| if (std.mem.eql(u8, m.title, title)) return m;
    return null;
}

pub fn createMilestone(
    self: *FakeForge,
    arena: Allocator,
    p: contract.MilestonePatch,
) Error!contract.Milestone {
    _ = arena;
    const call = try self.before();
    if (self.refused_milestone) |x| if (std.mem.eql(u8, x, p.title.?)) {
        self.last_problem = "title refused";
        return error.Rejected;
    };
    // GitHub: a title it has is 422 `already_exists`.
    if (self.repo.forge == .github and self.milestoneBy(p.title.?) != null) {
        self.last_problem = "already_exists";
        return error.Rejected;
    }
    const t = try self.useMilestone(p.title.?);
    const m = self.milestoneBy(t).?;
    try self.patchMilestone(m, p);
    self.writes += 1;
    try self.after(call);
    return m.*;
}

pub fn editMilestone(
    self: *FakeForge,
    arena: Allocator,
    id: u64,
    p: contract.MilestonePatch,
) Error!void {
    _ = arena;
    const call = try self.before();
    const m = for (self.ms.items) |*m| {
        if (m.id == id) break m;
    } else return self.notFound();
    // GitHub: a title another milestone has, open or closed, is 422.
    if (p.title) |t| if (self.repo.forge == .github) {
        const other = self.milestoneBy(t);
        if (other != null and other.?.id != id) {
            self.last_problem = "already_exists";
            return error.Rejected;
        }
    };
    try self.patchMilestone(m, p);
    self.writes += 1;
    try self.after(call);
}

/// A rename shows on its issues.
fn patchMilestone(self: *FakeForge, m: *contract.Milestone, p: contract.MilestonePatch) !void {
    if (p.title) |t| if (!std.mem.eql(u8, t, m.title)) {
        const new = try self.gpa.dupe(u8, t);
        for (self.list.items) |*i| if (i.milestone) |x| {
            if (std.mem.eql(u8, x, m.title)) i.milestone = new;
        };
        m.title = new;
    };
    if (p.description) |d| m.description = try self.gpa.dupe(u8, d);
    // Forgejo can't clear a due date: it keeps it.
    if (p.due) |d| if (d.len > 0) {
        m.due = try self.gpa.dupe(u8, d);
    } else if (self.repo.forge == .github) {
        m.due = null;
    };
    if (p.state) |s| m.state = s;
    m.updated = self.tick();
}

pub fn blockedBy(self: *FakeForge, arena: Allocator, number: u64) Error![]const u64 {
    _ = arena;
    _ = try self.before();
    try self.linksUp();
    const i = self.find(number) orelse return self.notFound();
    return i.blockers.items;
}

pub fn children(self: *FakeForge, arena: Allocator, number: u64) Error!?[]const u64 {
    _ = arena;
    _ = try self.before();
    try self.linksUp();
    if (!self.sub_issues) return null;
    const i = self.find(number) orelse return self.notFound();
    return i.kids.items;
}

pub fn link(self: *FakeForge, arena: Allocator, l: contract.Link, add: bool) Error!void {
    _ = arena;
    const call = try self.before();
    try self.linksUp();
    try self.mayWrite(l.number);
    const i = self.find(l.number) orelse return self.notFound();
    const list = switch (l.kind) {
        .blocked_by => &i.blockers,
        // Forgejo: the parent depends on the child.
        .child => if (self.sub_issues) &i.kids else &i.blockers,
    };
    const at = std.mem.findScalar(u64, list.items, l.other);
    // As the real ones (checked): Forgejo answers 500 with no message to
    // adding a dependency it has and to removing one it hasn't; GitHub 422
    // to a link it has, 200 to removing a blocker it hasn't, 404 to
    // removing a sub-issue it hasn't.
    if (add and at != null) {
        self.last_problem = "";
        return if (self.sub_issues) error.Rejected else error.BadResponse;
    }
    if (!add and at == null) {
        if (!self.sub_issues) {
            self.last_problem = "";
            return error.BadResponse;
        }
        if (l.kind == .child) return self.notFound();
        i.updated = self.tick();
        return;
    }
    if (add and l.kind == .child and self.sub_issues) if (self.max_kids) |m| {
        if (i.kids.items.len >= m) {
            self.last_problem = "too many sub-issues";
            return error.Rejected;
        }
    };
    // A child has one parent (GitHub's `replace_parent`).
    if (add and l.kind == .child) for (self.list.items) |*o| {
        if (std.mem.findScalar(u64, o.kids.items, l.other)) |k| _ = o.kids.orderedRemove(k);
    };
    if (add) {
        try list.append(self.gpa, l.other);
    } else {
        _ = list.orderedRemove(at.?);
    }
    i.updated = self.tick();
    self.writes += 1;
    try self.after(call);
}

pub fn originalUrl(self: *FakeForge, arena: Allocator) Error!?[]const u8 {
    _ = arena;
    _ = try self.before();
    return self.original_url;
}

pub fn canPush(self: *FakeForge, arena: Allocator) Error!?bool {
    _ = arena;
    _ = try self.before();
    for (self.collaborators) |c| if (std.mem.eql(u8, c, self.account.login)) return true;
    return false;
}

pub fn isPrivate(self: *FakeForge, arena: Allocator) Error!bool {
    _ = arena;
    _ = try self.before();
    return self.private;
}

pub fn me(self: *FakeForge, arena: Allocator) Error!contract.User {
    _ = arena;
    _ = try self.before();
    // A token limited to the repository, on Forgejo.
    if (self.me_refused) return error.Forbidden;
    return self.account;
}

pub fn createIssue(self: *FakeForge, arena: Allocator, n: contract.NewIssue) Error!contract.Made {
    const call = try self.before();
    try self.fits(n.body, false);
    try self.checkAssignees(n.assignees);
    const now = self.tick();
    const number = self.next_number;
    self.next_number += 1;
    self.next_id += 1;
    try self.list.append(self.gpa, .{
        .number = number,
        .id = self.next_id,
        .title = try self.gpa.dupe(u8, n.title),
        .body = try self.gpa.dupe(u8, n.body),
        .author = self.account.login,
        .labels = try self.labelsAs(n.labels),
        .assignees = try self.dupeList(n.assignees),
        .milestone = if (n.milestone) |m| try self.useMilestone(m) else null,
        .created = now,
        .updated = now,
    });
    self.writes += 1;
    try self.after(call);
    return .{
        .number = number,
        .id = self.next_id,
        .updated = time(now),
        .author = self.account,
        .observed = try self.toIssue(arena, self.list.getLast()),
    };
}

pub fn editIssue(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    p: contract.IssuePatch,
) Error!contract.Made {
    const call = try self.before();
    const i = self.find(number) orelse return self.notFound();
    try self.mayWrite(number);
    if (p.body) |b| try self.fits(b, false);
    if (self.no_duplicate_reason and p.state_reason == .duplicate) {
        self.last_problem = "state_reason: duplicate is not a valid value";
        return error.Rejected;
    }
    // Forgejo won't close an issue with open dependencies: 412.
    if (p.state == .closed and self.repo.forge != .github) for (i.blockers.items) |b| {
        const dep = self.find(b) orelse continue;
        if (dep.state == .closed) continue;
        self.last_problem = "cannot close this issue because it still has open dependencies";
        return error.Rejected;
    };
    if (p.assignees) |a| self.checkAssignees(a) catch |err| {
        // Forgejo's edit answers an assignee it can't take with 500.
        if (self.repo.forge == .github) return err;
        self.last_problem = "";
        return error.BadResponse;
    };
    const now = self.tick();
    if (p.title) |t| i.title = try self.gpa.dupe(u8, t);
    if (p.body) |b| i.body = try self.gpa.dupe(u8, b);
    if (p.labels) |l| i.labels = try self.labelsAs(l);
    if (p.assignees) |a| i.assignees = try self.dupeList(a);
    if (p.milestone) |m| i.milestone = if (m.len == 0) null else try self.useMilestone(m);
    if (p.state) |st| {
        if (st != i.state) i.closed = if (st == .closed) now else null;
        i.state = st;
        i.state_reason = if (st == .closed) p.state_reason else null;
    }
    i.updated = now;
    const me_ = named(self.account.login);
    const kinds = .{
        .{ "title", .title },         .{ "state", .state },         .{ "labels", .labels },
        .{ "assignees", .assignees }, .{ "milestone", .milestone },
    };
    inline for (kinds) |k| if (@field(p, k[0]) != null) {
        try i.events.append(self.gpa, .{ .kind = k[1], .actor = me_, .time = time(now) });
    };
    self.writes += 1;
    try self.after(call);
    return .{
        .number = number,
        .id = i.id,
        .updated = time(now),
        .observed = try self.toIssue(arena, i.*),
    };
}

pub fn deleteIssue(self: *FakeForge, arena: Allocator, number: u64) Error!bool {
    _ = arena;
    const call = try self.before();
    if (self.delete_forbidden) return error.Forbidden;
    if (!self.can_delete) return false;
    const i = self.find(number) orelse return self.notFound();
    i.deleted = true;
    self.writes += 1;
    try self.after(call);
    return true;
}

pub fn createComment(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    body: []const u8,
) Error!contract.MadeComment {
    _ = arena;
    const call = try self.before();
    const i = self.find(number) orelse return self.notFound();
    try self.mayWrite(number);
    if (self.max_body) |m| if (body.len > m) {
        self.last_problem = "body is too long";
        return error.Rejected;
    };
    try self.fits(body, true);
    if (self.fail_comment) |x| if (std.mem.find(u8, body, x) != null) {
        self.last_problem = "answered 502";
        return error.BadResponse;
    };
    const now = self.tick();
    self.next_id += 1;
    try i.comments.append(self.gpa, .{
        .id = self.next_id,
        .author = self.account.login,
        .body = try self.gpa.dupe(u8, body),
        .created = now,
        .updated = now,
    });
    i.updated = now;
    self.writes += 1;
    try self.after(call);
    return .{ .id = self.next_id, .updated = time(now), .author = self.account };
}

fn findComment(self: *FakeForge, number: u64, id: u64) Error!*Comment {
    const i = self.find(number) orelse return self.notFound();
    for (i.comments.items) |*c| if (c.id == id and !c.deleted) return c;
    return self.notFound();
}

pub fn editComment(
    self: *FakeForge,
    arena: Allocator,
    number: u64,
    id: u64,
    body: []const u8,
) Error!contract.MadeComment {
    _ = arena;
    const call = try self.before();
    try self.fits(body, true);
    const c = try self.findComment(number, id);
    const now = self.tick();
    c.body = try self.gpa.dupe(u8, body);
    c.updated = now;
    self.find(number).?.updated = now;
    self.writes += 1;
    try self.after(call);
    return .{ .id = id, .updated = time(now) };
}

pub fn deleteComment(self: *FakeForge, arena: Allocator, number: u64, id: u64) Error!void {
    _ = arena;
    const call = try self.before();
    const c = try self.findComment(number, id);
    c.deleted = true;
    self.find(number).?.updated = self.tick();
    self.writes += 1;
    try self.after(call);
}

pub fn timeline(self: *FakeForge, arena: Allocator, number: u64) Error![]const contract.Event {
    _ = arena;
    _ = try self.before();
    self.timeline_reads += 1;
    const i = self.find(number) orelse return self.notFound();
    return i.events.items;
}

/// A change by `login` on the forge, as its UI would make it: the field,
/// `updated` and a timeline event.
pub fn by(f: *FakeForge, number: u64, login: []const u8, kind: contract.Event.Kind) !*Issue {
    const i = f.find(number) orelse return error.NotFound;
    const now = f.tick();
    i.updated = now;
    try i.events.append(f.gpa, .{ .kind = kind, .actor = named(login), .time = time(now) });
    return i;
}

/// A comment by `login`, written on the forge.
pub fn commentBy(f: *FakeForge, number: u64, login: []const u8, body: []const u8) !u64 {
    const i = f.find(number) orelse return error.NotFound;
    const now = f.tick();
    f.next_id += 1;
    try i.comments.append(f.gpa, .{
        .id = f.next_id,
        .author = login,
        .body = try f.gpa.dupe(u8, body),
        .created = now,
        .updated = now,
    });
    i.updated = now;
    return f.next_id;
}

/// An issue opened on the forge by `login`.
pub fn openBy(f: *FakeForge, login: []const u8, title: []const u8, body: []const u8) !u64 {
    const now = f.tick();
    const n = f.next_number;
    f.next_number += 1;
    f.next_id += 1;
    try f.list.append(f.gpa, .{
        .number = n,
        .id = f.next_id,
        .title = try f.gpa.dupe(u8, title),
        .body = try f.gpa.dupe(u8, body),
        .author = login,
        .created = now,
        .updated = now,
    });
    return n;
}

pub fn createdBy(
    self: *FakeForge,
    arena: Allocator,
    login: []const u8,
    since: contract.Time,
) Error![]const contract.Issue {
    _ = try self.before();
    var out: std.ArrayList(contract.Issue) = .empty;
    for (self.list.items) |i| {
        if (i.deleted or i.pull_request or i.created < since.seconds) continue;
        if (std.mem.eql(u8, i.author, login)) try out.append(arena, try self.toIssue(arena, i));
    }
    return out.items;
}

test "the contracts" {
    contract.assertForge(FakeForge);
}
