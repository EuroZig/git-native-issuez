//! What one mirror showed when a run last looked or wrote: per issue its
//! number there and fingerprints of its fields and comments, as the forge
//! has them. A push sends what differs from it; a pull (later) takes what
//! changed against it. Kept in `refs/issuez-mirror/<name>`, a commit per
//! run whose tree holds one blob, `state`, in a line format:
//!
//! ```
//! issuez-mirror 1
//! url forgejo:acme/app
//! host codeberg.org
//! account mirror-bot 900
//! trusted old-bot 901
//! cursor 1700000000
//! listed 1700000500
//! full 1700000000
//! pending 8a1c…-uuid 1700000123
//! issue 8a1c…-uuid 12 4711
//!  title 3f2a9c…
//!  body 77ab01…
//!  state closed completed
//!  labels bug%2Cx ui
//!  assignees ada
//!  milestone v1.0
//!  comment 0123abcd… 990001 5e6f…
//! rel 12 1700000000 3 3,4 5
//! ms 5d2e…-uuid 3 v1.0 9a0b… 2026-12-01 open
//! img 5b0c…-uuid https://codeberg.org/attachments/1f2e…
//! noimg https://codeberg.org/attachments/9a9a…
//! person ada ada@example.org
//! ```
//!
//! `trusted`: accounts the mirror wrote as there before `account` (a
//! token switched, say): text marked by them is a copy of ours too. Text
//! marked by anyone else isn't (`trusts`).
//!
//! `listed`: when the last listing of the forge began (the next lists
//! what changed since, with some overlap); `full`: when the last listing
//! of every issue did (the hub's clock), for what a listing of changes
//! can't show (deletes, transfers, reactions). An issue's `hubreact`:
//! the hub's reactions last synced there, as a fingerprint.
//!
//! `rel`: an issue's blockers and sub-issues there, by number (`-` for
//! none), with its `updated` and the forge's count of them when seen.
//! `ms`: a catalog milestone and its milestone there (ID, title,
//! description fingerprint, due date or `-`, state, and `kept` when the
//! forge keeps a date the catalog cleared). `img`: an attachment
//! here and its URL there, uploaded or downloaded; `noimg`: an image
//! there that can't be one here (too large, not an image). `noduplicate`:
//! the forge refused `duplicate` as a close's reason (an older GitHub
//! Enterprise Server): closes there say not planned. `person`: a
//! login there and the email its profile gave an import, which the hub
//! knows the person by: an assignee goes back to that login.
//!
//! Values are percent-encoded where they would break a line or a word.
//! Text is kept as a fingerprint (the first 16 bytes of its SHA-256, in
//! hex; of bodies and comments without what a mirror adds around them),
//! sets and names as values (the pull's three-way merge needs the
//! base). A state that doesn't parse is no state: the run rebuilds it.

const std = @import("std");
const Allocator = std.mem.Allocator;
const object = @import("../backend/object.zig");
const contract_b = @import("../backend/contract.zig");
const ic = @import("../import/contract.zig");
const Oid = object.Oid;

pub const ref_prefix = "refs/issuez-mirror/";
const version_line = "issuez-mirror 1";

pub const Fingerprint = [32]u8;

/// `fingerprint` of `text` with `\r\n` as `\n`, without copying it.
pub fn textPrint(text: []const u8) Fingerprint {
    var h = std.crypto.hash.sha2.Sha256.init(.{});
    var rest = text;
    while (std.mem.find(u8, rest, "\r\n")) |at| {
        h.update(rest[0..at]);
        rest = rest[at + 1 ..];
    }
    h.update(rest);
    var digest: [32]u8 = undefined;
    h.final(&digest);
    var out: Fingerprint = undefined;
    _ = std.fmt.bufPrint(&out, "{x}", .{digest[0..16]}) catch unreachable;
    return out;
}

pub fn fingerprint(text: []const u8) Fingerprint {
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &digest, .{});
    var out: Fingerprint = undefined;
    _ = std.fmt.bufPrint(&out, "{x}", .{digest[0..16]}) catch unreachable;
    return out;
}

pub const Comment = struct {
    /// The hub comment's commit, hex.
    oid: []const u8,
    /// Its ID on the forge.
    id: u64,
    /// Of its text as the forge has it.
    body: Fingerprint,
    /// Of the line the copy says who wrote it on (`text.headerOf`); null
    /// from before it was kept.
    header: ?Fingerprint = null,
};

pub const Issue = struct {
    /// The hub issue's full ID.
    uuid: []const u8,
    number: u64,
    /// The forge's own ID of it, when known.
    id: ?u64 = null,
    title: Fingerprint,
    body: Fingerprint,
    state: ic.State = .open,
    reason: ?ic.StateReason = null,
    labels: []const []const u8 = &.{},
    /// Of `labels`, those the hub had no room for (its limit): the push
    /// leaves them there.
    left_labels: []const []const u8 = &.{},
    assignees: []const []const u8 = &.{},
    milestone: ?[]const u8 = null,
    /// Assignees the forge refused: not tried again until the hub's change.
    refused: []const []const u8 = &.{},
    /// The forge's `updated_at` and comment count when last seen: unchanged,
    /// the pull doesn't look closer.
    updated: i64 = 0,
    remote_comments: u32 = 0,
    /// Of the header line the copy shows (`text.headerOf`): who, where,
    /// and its other copies.
    header: ?Fingerprint = null,
    /// Its conversation locked there.
    locked: bool = false,
    /// Reactions of people (not the sync account) there, last seen.
    reactions: []const SeenReaction = &.{},
    /// The forge's count of them, where it says (GitHub).
    reaction_total: ?u32 = null,
    /// The hub's reactions when last synced there (`reactionsPrint`):
    /// unchanged, and the issue not listed, they aren't read again.
    hub_reactions: ?Fingerprint = null,
    comments: []const Comment = &.{},
    /// The copy's body was cut for GitHub's limit (`exporter.fit`): an
    /// edit of it there would cut the text here, and isn't taken in.
    cut: bool = false,
    /// The same for comments, by their hub commit (hex).
    cut_comments: []const []const u8 = &.{},

    pub fn cutComment(i: Issue, oid: []const u8) bool {
        for (i.cut_comments) |c| if (std.mem.eql(u8, c, oid)) return true;
        return false;
    }

    pub fn comment(i: Issue, oid: []const u8) ?Comment {
        for (i.comments) |c| if (std.mem.eql(u8, c.oid, oid)) return c;
        return null;
    }
};

/// A reaction there: on the issue (comment 0) or a comment, by a login.
pub const SeenReaction = struct { comment: u64, content: []const u8, login: []const u8 };

/// A number there and an issue here.
pub const Pair = struct { number: u64, uuid: []const u8 };

/// State ref suffix for an export without a configured mirror.
pub fn exportName(arena: Allocator, r: ic.Repository) Allocator.Error![]const u8 {
    const name = try std.fmt.allocPrint(arena, "{s}-{s}-{s}-{s}", .{
        r.forge.prefix(), r.host, r.owner, r.name,
    });
    for (name) |*c| switch (c.*) {
        'a'...'z', 'A'...'Z', '0'...'9', '-', '_' => {},
        else => c.* = '_',
    };
    if (name.len <= max_name) return name;
    // Too long for a state name: its start and a digest of the whole.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &digest, .{});
    return std.fmt.allocPrint(arena, "{s}-{x}", .{ name[0 .. max_name - 17], digest[0..8] });
}

/// The longest state name (`refs/issuez-mirror/<name>`).
const max_name = 64;

/// An issue being made on the forge: written before the create, gone with
/// its record, so a run that stopped in between looks for it by marker.
pub const Pending = struct {
    uuid: []const u8,
    since: i64,
    account: ?ic.User = null,
};

/// An issue's blockers and sub-issues there, last seen or written. On
/// Forgejo `children` are the dependencies the mirror made for them.
pub const Relations = struct {
    number: u64,
    updated: i64 = 0,
    count: ?u32 = null,
    blocked_by: []const u64 = &.{},
    children: []const u64 = &.{},
};

/// A catalog milestone and the forge's, as last seen or written.
pub const Milestone = struct {
    uuid: []const u8,
    id: u64,
    title: []const u8,
    description: Fingerprint,
    due: ?[]const u8 = null,
    state: ic.State = .open,
    /// `due` is the forge's, which it keeps though the catalog's has none:
    /// Forgejo can't clear a due date.
    kept_due: bool = false,
};

/// An attachment here and the same image there.
pub const Image = struct { uuid: []const u8, url: []const u8 };

/// A login there and the email the hub knows its person by.
pub const Person = struct { login: []const u8, email: []const u8 };

fn sortedCopy(
    comptime T: type,
    arena: Allocator,
    items: []const T,
    comptime lessThan: fn (void, T, T) bool,
) Allocator.Error![]T {
    const out = try arena.dupe(T, items);
    std.mem.sort(T, out, {}, lessThan);
    return out;
}

/// `State.serialize`'s order.
const Order = struct {
    fn text(_: void, a: []const u8, b: []const u8) bool {
        return std.mem.lessThan(u8, a, b);
    }
    fn user(_: void, a: ic.User, b: ic.User) bool {
        return std.mem.lessThan(u8, a.login, b.login);
    }
    fn number(_: void, a: u64, b: u64) bool {
        return a < b;
    }
    fn pending(_: void, a: Pending, b: Pending) bool {
        return std.mem.lessThan(u8, a.uuid, b.uuid);
    }
    fn pair(_: void, a: Pair, b: Pair) bool {
        if (a.number != b.number) return a.number < b.number;
        return std.mem.lessThan(u8, a.uuid, b.uuid);
    }
    fn issue(_: void, a: Issue, b: Issue) bool {
        if (a.number != b.number) return a.number < b.number;
        return std.mem.lessThan(u8, a.uuid, b.uuid);
    }
    fn reaction(_: void, a: SeenReaction, b: SeenReaction) bool {
        if (a.comment != b.comment) return a.comment < b.comment;
        const by_content = std.mem.order(u8, a.content, b.content);
        if (by_content != .eq) return by_content == .lt;
        return std.mem.lessThan(u8, a.login, b.login);
    }
    fn relations(_: void, a: Relations, b: Relations) bool {
        return a.number < b.number;
    }
    fn person(_: void, a: Person, b: Person) bool {
        return std.mem.lessThan(u8, a.login, b.login);
    }
    fn milestone(_: void, a: Milestone, b: Milestone) bool {
        return std.mem.lessThan(u8, a.uuid, b.uuid);
    }
    fn image(_: void, a: Image, b: Image) bool {
        const by_uuid = std.mem.order(u8, a.uuid, b.uuid);
        if (by_uuid != .eq) return by_uuid == .lt;
        return std.mem.lessThan(u8, a.url, b.url);
    }
};

pub const State = struct {
    url: []const u8 = "",
    host: []const u8 = "",
    account: ?ic.User = null,
    /// Accounts the mirror wrote as there before `account`, by login:
    /// what they marked is ours too. Only ever added to by a run writing
    /// as another account, never by what the forge says.
    trusted: std.ArrayList(ic.User) = .empty,
    /// Changes before this time were seen (the pull's `since`).
    cursor: i64 = 0,
    /// When the last mirror run that changed something ended, in the
    /// hub's time (a run that changes nothing writes no state).
    last_run: i64 = 0,
    /// When the last listing of this forge began, in the hub's time: the
    /// next lists only what changed since (with some overlap). Like
    /// `last_run`, alone it writes no state.
    listed: i64 = 0,
    /// When the last listing of every issue there began: what a listing
    /// of changes doesn't show (deletes, transfers, reactions) waits for
    /// the next.
    full: i64 = 0,
    /// A listing of every issue was asked for (a copy gone there, or two
    /// hosts' states combined): the next run lists every issue, also with
    /// `incremental`, which skips only the daily one.
    relist: bool = false,
    /// Numbers that left this forge (transferred): not this issue any more.
    gone: std.ArrayList(u64) = .empty,
    /// Comments a moderator hid there (by their ID there): deleted here and
    /// on the other forges, never there; unhidden, restored here.
    hidden: std.ArrayList(u64) = .empty,
    /// Issues there that look like one here (same title, created within a
    /// minute): neither imported nor exported until `mirror link` says.
    proposals: std.ArrayList(Pair) = .empty,
    /// Pairs `mirror link --reject` kept apart for good.
    apart: std.ArrayList(Pair) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    issues: std.ArrayList(Issue) = .empty,
    relations: std.ArrayList(Relations) = .empty,
    milestones: std.ArrayList(Milestone) = .empty,
    images: std.ArrayList(Image) = .empty,
    refused_images: std.ArrayList([]const u8) = .empty,
    /// The forge refused `duplicate` as a close's reason (GitHub
    /// Enterprise Server before it had one): not planned there instead.
    no_duplicate: bool = false,
    /// Logins there whose profile gave an import the email the hub knows
    /// them by (not that forge's noreply address).
    people: std.ArrayList(Person) = .empty,

    /// The next run lists every issue, also with `incremental`.
    pub fn relistAll(s: *State) void {
        s.full = 0;
        s.relist = true;
    }

    pub fn matches(s: *const State, r: ic.Repository) bool {
        var saved = ic.Repository.parseUrl(s.url) catch return false;
        if (s.host.len > 0) saved.host = s.host;
        return saved.eql(r);
    }

    pub fn imageUrl(s: *const State, uuid: []const u8) ?[]const u8 {
        for (s.images.items) |m| if (std.mem.eql(u8, m.uuid, uuid)) return m.url;
        return null;
    }

    pub fn imageOf(s: *const State, url: []const u8) ?[]const u8 {
        for (s.images.items) |m| if (std.mem.eql(u8, m.url, url)) return m.uuid;
        return null;
    }

    pub fn refusedImage(s: *const State, url: []const u8) bool {
        for (s.refused_images.items) |u| if (std.mem.eql(u8, u, url)) return true;
        return false;
    }

    /// The login there of the person the hub knows by `email`.
    pub fn loginOf(s: *const State, email: []const u8) ?[]const u8 {
        for (s.people.items) |p| if (std.ascii.eqlIgnoreCase(p.email, email)) return p.login;
        return null;
    }

    /// Notes `p`, replacing what was known of its login.
    pub fn putPerson(s: *State, arena: Allocator, p: Person) Allocator.Error!void {
        for (s.people.items) |*x| if (std.mem.eql(u8, x.login, p.login)) {
            x.* = p;
            return;
        };
        try s.people.append(arena, p);
    }

    pub fn milestoneOf(s: *State, uuid: []const u8) ?*Milestone {
        for (s.milestones.items) |*m| if (std.mem.eql(u8, m.uuid, uuid)) return m;
        return null;
    }

    pub fn relationsOf(s: *State, number: u64) ?*Relations {
        for (s.relations.items) |*r| if (r.number == number) return r;
        return null;
    }

    pub fn putRelations(s: *State, arena: Allocator, r: Relations) Allocator.Error!void {
        if (s.relationsOf(r.number)) |x| x.* = r else try s.relations.append(arena, r);
    }

    pub fn proposed(s: *const State, uuid: []const u8) bool {
        for (s.proposals.items) |p| if (std.mem.eql(u8, p.uuid, uuid)) return true;
        return false;
    }

    pub fn isApart(s: *const State, number: u64, uuid: []const u8) bool {
        for (s.apart.items) |p| {
            if (p.number == number and std.mem.eql(u8, p.uuid, uuid)) return true;
        }
        return false;
    }

    pub fn isGone(s: *const State, number: u64) bool {
        return std.mem.findScalar(u64, s.gone.items, number) != null;
    }

    pub fn findPtr(s: *State, uuid: []const u8) ?*Issue {
        for (s.issues.items) |*i| if (std.mem.eql(u8, i.uuid, uuid)) return i;
        return null;
    }

    pub fn find(s: *const State, uuid: []const u8) ?*const Issue {
        for (s.issues.items) |*i| if (std.mem.eql(u8, i.uuid, uuid)) return i;
        return null;
    }

    /// Replaces or adds.
    pub fn put(s: *State, arena: Allocator, issue: Issue) Allocator.Error!void {
        for (s.issues.items) |*i| if (std.mem.eql(u8, i.uuid, issue.uuid)) {
            i.* = issue;
            return;
        };
        try s.issues.append(arena, issue);
    }

    pub fn remove(s: *State, uuid: []const u8) void {
        for (s.issues.items, 0..) |i, n| if (std.mem.eql(u8, i.uuid, uuid)) {
            _ = s.issues.orderedRemove(n);
            return;
        };
    }

    pub fn pendingFor(s: *const State, uuid: []const u8) ?Pending {
        for (s.pending.items) |p| if (std.mem.eql(u8, p.uuid, uuid)) return p;
        return null;
    }

    pub fn addPending(s: *State, arena: Allocator, p: Pending) !void {
        s.dropPending(p.uuid);
        try s.pending.append(arena, p);
    }

    pub fn dropPending(s: *State, uuid: []const u8) void {
        for (s.pending.items, 0..) |p, n| if (std.mem.eql(u8, p.uuid, uuid)) {
            _ = s.pending.orderedRemove(n);
            return;
        };
    }

    /// In one order, whatever order the lists were built in: equal
    /// states are equal bytes (an unchanged state is no new blob). Issues
    /// by number, relations by number, the rest by ID; sets sorted;
    /// comments as the forge orders them.
    pub fn serialize(s: *const State, arena: Allocator) Allocator.Error![]const u8 {
        const c = try sorted(s, arena);
        var aw: std.Io.Writer.Allocating = .init(arena);
        const w = &aw.writer;
        write(&c, w) catch return error.OutOfMemory;
        return aw.written();
    }

    /// A copy whose lists are in `serialize`'s order.
    /// The account a run writes as: the one before it stays trusted.
    pub fn setAccount(s: *State, arena: Allocator, user: ic.User) Allocator.Error!void {
        if (s.account) |old| if (!old.sameAccount(user)) {
            for (s.trusted.items) |t| {
                if (t.sameAccount(old)) break;
            } else try s.trusted.append(arena, old);
        };
        s.account = user;
    }

    pub fn isHidden(s: *const State, id: u64) bool {
        return std.mem.findScalar(u64, s.hidden.items, id) != null;
    }

    /// Whether text marked by this author is a copy this mirror made.
    pub fn trusts(s: *const State, author: ic.User) bool {
        if (s.account) |a| if (a.sameAccount(author)) return true;
        for (s.trusted.items) |t| if (t.sameAccount(author)) return true;
        return false;
    }

    fn sorted(s: *const State, arena: Allocator) Allocator.Error!State {
        var c = s.*;
        c.trusted = .fromOwnedSlice(try sortedCopy(ic.User, arena, s.trusted.items, Order.user));
        c.gone = .fromOwnedSlice(try sortedCopy(u64, arena, s.gone.items, Order.number));
        c.hidden = .fromOwnedSlice(try sortedCopy(u64, arena, s.hidden.items, Order.number));
        c.pending = .fromOwnedSlice(try sortedCopy(Pending, arena, s.pending.items, Order.pending));
        c.proposals = .fromOwnedSlice(try sortedCopy(Pair, arena, s.proposals.items, Order.pair));
        c.apart = .fromOwnedSlice(try sortedCopy(Pair, arena, s.apart.items, Order.pair));
        const issues = try sortedCopy(Issue, arena, s.issues.items, Order.issue);
        for (issues) |*i| {
            i.labels = try sortedCopy([]const u8, arena, i.labels, Order.text);
            i.left_labels = try sortedCopy([]const u8, arena, i.left_labels, Order.text);
            i.assignees = try sortedCopy([]const u8, arena, i.assignees, Order.text);
            i.refused = try sortedCopy([]const u8, arena, i.refused, Order.text);
            i.reactions = try sortedCopy(SeenReaction, arena, i.reactions, Order.reaction);
            i.cut_comments = try sortedCopy([]const u8, arena, i.cut_comments, Order.text);
        }
        c.issues = .fromOwnedSlice(issues);
        const relations = try sortedCopy(Relations, arena, s.relations.items, Order.relations);
        for (relations) |*r| {
            r.blocked_by = try sortedCopy(u64, arena, r.blocked_by, Order.number);
            r.children = try sortedCopy(u64, arena, r.children, Order.number);
        }
        c.relations = .fromOwnedSlice(relations);
        c.milestones = .fromOwnedSlice(
            try sortedCopy(Milestone, arena, s.milestones.items, Order.milestone),
        );
        c.images = .fromOwnedSlice(try sortedCopy(Image, arena, s.images.items, Order.image));
        c.refused_images = .fromOwnedSlice(
            try sortedCopy([]const u8, arena, s.refused_images.items, Order.text),
        );
        c.people = .fromOwnedSlice(try sortedCopy(Person, arena, s.people.items, Order.person));
        return c;
    }

    fn write(s: *const State, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{s}\nurl {f}\nhost {f}\n", .{ version_line, enc(s.url), enc(s.host) });
        if (s.account) |a| try w.print("account {f} {d}\n", .{ enc(a.login), a.id orelse 0 });
        for (s.trusted.items) |t| {
            try w.print("trusted {f} {d}\n", .{ enc(t.login), t.id orelse 0 });
        }
        try w.print("cursor {d}\n", .{s.cursor});
        if (s.last_run != 0) try w.print("lastrun {d}\n", .{s.last_run});
        if (s.listed != 0) try w.print("listed {d}\n", .{s.listed});
        if (s.full != 0) try w.print("full {d}\n", .{s.full});
        if (s.relist) try w.writeAll("relist\n");
        if (s.gone.items.len > 0) {
            try w.writeAll("gone");
            for (s.gone.items) |n| try w.print(" {d}", .{n});
            try w.writeAll("\n");
        }
        if (s.hidden.items.len > 0) {
            try w.writeAll("hidden");
            for (s.hidden.items) |n| try w.print(" {d}", .{n});
            try w.writeAll("\n");
        }
        for (s.pending.items) |p| {
            try w.print("pending {s} {d}", .{ p.uuid, p.since });
            if (p.account) |a| try w.print(" {f} {d}", .{ enc(a.login), a.id orelse 0 });
            try w.writeByte('\n');
        }
        for (s.proposals.items) |p| try w.print("propose {d} {s}\n", .{ p.number, p.uuid });
        for (s.apart.items) |p| try w.print("apart {d} {s}\n", .{ p.number, p.uuid });
        for (s.issues.items) |i| {
            try w.print("issue {s} {d} {d}\n", .{ i.uuid, i.number, i.id orelse 0 });
            try w.print(" title {s}\n body {s}\n state {t}", .{ i.title, i.body, i.state });
            if (i.reason) |r| try w.print(" {t}", .{r});
            try w.writeAll("\n labels");
            for (i.labels) |l| try w.print(" {f}", .{enc(l)});
            try w.writeAll("\n assignees");
            for (i.assignees) |l| try w.print(" {f}", .{enc(l)});
            try w.writeAll("\n");
            if (i.milestone) |m| try w.print(" milestone {f}\n", .{enc(m)});
            if (i.header) |f| try w.print(" header {s}\n", .{f});
            if (i.locked) try w.writeAll(" locked\n");
            if (i.cut) try w.writeAll(" cut\n");
            for (i.cut_comments) |c| try w.print(" cutcomment {s}\n", .{c});
            for (i.left_labels) |l| try w.print(" leftlabel {f}\n", .{enc(l)});
            for (i.reactions) |r| try w.print(" react {d} {f} {f}\n", .{
                r.comment, enc(r.content), enc(r.login),
            });
            if (i.reaction_total) |t| try w.print(" rtotal {d}\n", .{t});
            if (i.hub_reactions) |f| try w.print(" hubreact {s}\n", .{f});
            if (i.updated != 0 or i.remote_comments != 0)
                try w.print(" seen {d} {d}\n", .{ i.updated, i.remote_comments });
            if (i.refused.len > 0) {
                try w.writeAll(" refused");
                for (i.refused) |l| try w.print(" {f}", .{enc(l)});
                try w.writeAll("\n");
            }
            for (i.comments) |c| {
                try w.print(" comment {s} {d} {s}", .{ c.oid, c.id, c.body });
                if (c.header) |h| try w.print(" {s}", .{h});
                try w.writeAll("\n");
            }
        }
        for (s.milestones.items) |m| {
            try w.print("ms {s} {d} {f} {s} {s} {t}{s}\n", .{
                m.uuid,           m.id,    enc(m.title),                    m.description,
                m.due orelse "-", m.state, if (m.kept_due) " kept" else "",
            });
        }
        for (s.images.items) |m| try w.print("img {s} {f}\n", .{ m.uuid, enc(m.url) });
        for (s.refused_images.items) |u| try w.print("noimg {f}\n", .{enc(u)});
        if (s.no_duplicate) try w.writeAll("noduplicate\n");
        for (s.people.items) |p| try w.print("person {f} {f}\n", .{ enc(p.login), enc(p.email) });
        for (s.relations.items) |r| {
            try w.print("rel {d} {d} ", .{ r.number, r.updated });
            if (r.count) |c| try w.print("{d}", .{c}) else try w.writeAll("-");
            try writeNumbers(w, r.blocked_by);
            try writeNumbers(w, r.children);
            try w.writeAll("\n");
        }
    }

    fn writeNumbers(w: *std.Io.Writer, ns: []const u64) std.Io.Writer.Error!void {
        if (ns.len == 0) return w.writeAll(" -");
        for (ns, 0..) |n, k| try w.print("{s}{d}", .{ if (k == 0) " " else ",", n });
    }

    pub const ParseError = error{ InvalidState, OutOfMemory };

    pub fn parse(arena: Allocator, text: []const u8) ParseError!State {
        var s: State = .{};
        var lines = std.mem.splitScalar(u8, text, '\n');
        const first = lines.next() orelse return error.InvalidState;
        if (!std.mem.eql(u8, first, version_line)) return error.InvalidState;
        var current: ?*Issue = null;
        var comments: std.ArrayList(Comment) = .empty;
        var labels: std.ArrayList([]const u8) = .empty;
        // Under a top-level key this version doesn't know.
        var skipping = false;
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            var words = std.mem.tokenizeScalar(u8, line, ' ');
            const key = words.next() orelse return error.InvalidState;
            if (line[0] == ' ') {
                if (skipping) continue;
                const i = current orelse return error.InvalidState;
                if (std.mem.eql(u8, key, "title")) {
                    i.title = try fp(words.next());
                } else if (std.mem.eql(u8, key, "body")) {
                    i.body = try fp(words.next());
                } else if (std.mem.eql(u8, key, "state")) {
                    i.state = std.meta.stringToEnum(ic.State, words.next() orelse "") orelse
                        return error.InvalidState;
                    if (words.next()) |r| i.reason = std.meta.stringToEnum(ic.StateReason, r) orelse
                        return error.InvalidState;
                } else if (std.mem.eql(u8, key, "labels") or std.mem.eql(u8, key, "assignees") or
                    std.mem.eql(u8, key, "refused"))
                {
                    labels = .empty;
                    while (words.next()) |v| try labels.append(arena, try dec(arena, v));
                    switch (key[0]) {
                        'l' => i.labels = labels.items,
                        'a' => i.assignees = labels.items,
                        else => i.refused = labels.items,
                    }
                } else if (std.mem.eql(u8, key, "react")) {
                    var list: std.ArrayList(SeenReaction) = .empty;
                    try list.appendSlice(arena, i.reactions);
                    try list.append(arena, .{
                        .comment = try num(words.next()),
                        .content = try dec(arena, words.next() orelse return error.InvalidState),
                        .login = try dec(arena, words.next() orelse return error.InvalidState),
                    });
                    i.reactions = list.items;
                } else if (std.mem.eql(u8, key, "rtotal")) {
                    i.reaction_total = std.math.cast(u32, try num(words.next())) orelse
                        return error.InvalidState;
                } else if (std.mem.eql(u8, key, "header")) {
                    i.header = try fp(words.next());
                } else if (std.mem.eql(u8, key, "footer")) {
                    // Of the links footer copies had before the header line
                    // took its links: unlike any header, so they're rewritten.
                    _ = try fp(words.next());
                } else if (std.mem.eql(u8, key, "locked")) {
                    i.locked = true;
                } else if (std.mem.eql(u8, key, "cut")) {
                    i.cut = true;
                } else if (std.mem.eql(u8, key, "cutcomment")) {
                    const oid = words.next() orelse return error.InvalidState;
                    var list: std.ArrayList([]const u8) = .empty;
                    try list.appendSlice(arena, i.cut_comments);
                    try list.append(arena, try arena.dupe(u8, oid));
                    i.cut_comments = list.items;
                } else if (std.mem.eql(u8, key, "leftlabel")) {
                    const label = words.next() orelse return error.InvalidState;
                    var list: std.ArrayList([]const u8) = .empty;
                    try list.appendSlice(arena, i.left_labels);
                    try list.append(arena, try dec(arena, label));
                    i.left_labels = list.items;
                } else if (std.mem.eql(u8, key, "hubreact")) {
                    i.hub_reactions = try fp(words.next());
                } else if (std.mem.eql(u8, key, "seen")) {
                    i.updated = std.fmt.parseInt(i64, words.next() orelse "", 10) catch
                        return error.InvalidState;
                    i.remote_comments = std.math.cast(u32, try num(words.next())) orelse
                        return error.InvalidState;
                } else if (std.mem.eql(u8, key, "milestone")) {
                    i.milestone = try dec(arena, words.next() orelse return error.InvalidState);
                } else if (std.mem.eql(u8, key, "comment")) {
                    const oid = words.next() orelse return error.InvalidState;
                    try comments.append(arena, .{
                        .oid = try arena.dupe(u8, oid),
                        .id = try num(words.next()),
                        .body = try fp(words.next()),
                        .header = if (words.next()) |h| try fp(h) else null,
                    });
                    i.comments = comments.items;
                }
                // Any other key: a later version's, skipped (see below).
                continue;
            }
            skipping = false;
            current = null;
            if (std.mem.eql(u8, key, "url")) {
                s.url = try dec(arena, words.next() orelse "");
            } else if (std.mem.eql(u8, key, "host")) {
                s.host = try dec(arena, words.next() orelse "");
            } else if (std.mem.eql(u8, key, "account")) {
                const login = try dec(arena, words.next() orelse return error.InvalidState);
                const id = try num(words.next());
                s.account = .{ .login = login, .id = if (id == 0) null else id };
            } else if (std.mem.eql(u8, key, "trusted")) {
                const login = try dec(arena, words.next() orelse return error.InvalidState);
                const id = try num(words.next());
                try s.trusted.append(arena, .{ .login = login, .id = if (id == 0) null else id });
            } else if (std.mem.eql(u8, key, "cursor")) {
                s.cursor = std.fmt.parseInt(i64, words.next() orelse "", 10) catch
                    return error.InvalidState;
            } else if (std.mem.eql(u8, key, "lastrun")) {
                s.last_run = std.fmt.parseInt(i64, words.next() orelse "", 10) catch
                    return error.InvalidState;
            } else if (std.mem.eql(u8, key, "listed")) {
                s.listed = std.fmt.parseInt(i64, words.next() orelse "", 10) catch
                    return error.InvalidState;
            } else if (std.mem.eql(u8, key, "full")) {
                s.full = std.fmt.parseInt(i64, words.next() orelse "", 10) catch
                    return error.InvalidState;
            } else if (std.mem.eql(u8, key, "gone")) {
                while (words.next()) |w| try s.gone.append(arena, try num(w));
            } else if (std.mem.eql(u8, key, "hidden")) {
                while (words.next()) |w| try s.hidden.append(arena, try num(w));
            } else if (std.mem.eql(u8, key, "propose") or std.mem.eql(u8, key, "apart")) {
                const number = try num(words.next());
                const uuid = try arena.dupe(u8, words.next() orelse return error.InvalidState);
                const list = if (key[0] == 'p') &s.proposals else &s.apart;
                try list.append(arena, .{ .number = number, .uuid = uuid });
            } else if (std.mem.eql(u8, key, "ms")) {
                const uuid = try arena.dupe(u8, words.next() orelse return error.InvalidState);
                const id = try num(words.next());
                const title = try dec(arena, words.next() orelse return error.InvalidState);
                const description = try fp(words.next());
                const due = words.next() orelse return error.InvalidState;
                const st = std.meta.stringToEnum(ic.State, words.next() orelse "") orelse
                    return error.InvalidState;
                const kept = std.mem.eql(u8, words.next() orelse "", "kept");
                try s.milestones.append(arena, .{
                    .uuid = uuid,
                    .id = id,
                    .title = title,
                    .description = description,
                    .due = if (std.mem.eql(u8, due, "-")) null else try arena.dupe(u8, due),
                    .state = st,
                    .kept_due = kept,
                });
            } else if (std.mem.eql(u8, key, "img")) {
                const uuid = try arena.dupe(u8, words.next() orelse return error.InvalidState);
                const url = try dec(arena, words.next() orelse return error.InvalidState);
                try s.images.append(arena, .{ .uuid = uuid, .url = url });
            } else if (std.mem.eql(u8, key, "noduplicate")) {
                s.no_duplicate = true;
            } else if (std.mem.eql(u8, key, "relist")) {
                s.relist = true;
            } else if (std.mem.eql(u8, key, "noimg")) {
                const url = try dec(arena, words.next() orelse return error.InvalidState);
                try s.refused_images.append(arena, url);
            } else if (std.mem.eql(u8, key, "person")) {
                const login = try dec(arena, words.next() orelse return error.InvalidState);
                const email = try dec(arena, words.next() orelse return error.InvalidState);
                try s.people.append(arena, .{ .login = login, .email = email });
            } else if (std.mem.eql(u8, key, "rel")) {
                const number = try num(words.next());
                const updated = std.fmt.parseInt(i64, words.next() orelse "", 10) catch
                    return error.InvalidState;
                const c = words.next() orelse return error.InvalidState;
                const count: ?u32 = if (std.mem.eql(u8, c, "-"))
                    null
                else
                    std.math.cast(u32, try num(c)) orelse return error.InvalidState;
                try s.relations.append(arena, .{
                    .number = number,
                    .updated = updated,
                    .count = count,
                    .blocked_by = try numbers(arena, words.next()),
                    .children = try numbers(arena, words.next()),
                });
            } else if (std.mem.eql(u8, key, "pending")) {
                const uuid = try arena.dupe(u8, words.next() orelse return error.InvalidState);
                const since = std.fmt.parseInt(i64, words.next() orelse "", 10) catch
                    return error.InvalidState;
                const account: ?ic.User = if (words.next()) |token| blk: {
                    const login = try dec(arena, token);
                    const id = try num(words.next());
                    break :blk .{ .login = login, .id = if (id == 0) null else id };
                } else null;
                try s.pending.append(arena, .{ .uuid = uuid, .since = since, .account = account });
            } else if (std.mem.eql(u8, key, "issue")) {
                const uuid = try arena.dupe(u8, words.next() orelse return error.InvalidState);
                const number = try num(words.next());
                const id = try num(words.next());
                try s.issues.append(arena, .{
                    .uuid = uuid,
                    .number = number,
                    .id = if (id == 0) null else id,
                    .title = fingerprint(""),
                    .body = fingerprint(""),
                });
                current = &s.issues.items[s.issues.items.len - 1];
                comments = .empty;
            } else {
                // A key a later version writes: skipped, so a run of this one
                // keeps the rest of a state it shares with newer hosts instead
                // of starting over. What older versions must not read gets a
                // new `version_line`.
                current = null;
                skipping = true;
            }
        }
        return s;
    }

    fn fp(word: ?[]const u8) ParseError!Fingerprint {
        const w = word orelse return error.InvalidState;
        if (w.len != 32) return error.InvalidState;
        for (w) |c| if (!std.ascii.isHex(c)) return error.InvalidState;
        return w[0..32].*;
    }

    fn num(word: ?[]const u8) ParseError!u64 {
        return std.fmt.parseInt(u64, word orelse return error.InvalidState, 10) catch
            error.InvalidState;
    }

    fn numbers(arena: Allocator, word: ?[]const u8) ParseError![]const u64 {
        const w = word orelse return error.InvalidState;
        if (std.mem.eql(u8, w, "-")) return &.{};
        var out: std.ArrayList(u64) = .empty;
        var it = std.mem.splitScalar(u8, w, ',');
        while (it.next()) |n| try out.append(arena, try num(n));
        return out.items;
    }
};

fn enc(s: []const u8) Encoded {
    return .{ .s = s };
}

const Encoded = struct {
    s: []const u8,
    pub fn format(e: Encoded, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (e.s.len == 0) return w.writeAll("%");
        for (e.s) |c| switch (c) {
            ' ', '\t', '\r', '\n', '%', 0...8, 11, 12, 14...31, 127 => {
                try w.print("%{X:0>2}", .{c});
            },
            else => try w.writeByte(c),
        };
    }
};

fn dec(arena: Allocator, s: []const u8) State.ParseError![]const u8 {
    if (std.mem.eql(u8, s, "%")) return "";
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '%') {
            try out.append(arena, s[i]);
            continue;
        }
        if (i + 3 > s.len) return error.InvalidState;
        const b = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.InvalidState;
        try out.append(arena, b);
        i += 2;
    }
    return out.items;
}

/// `refs/issuez-mirror/<name>` on a backend: load, and save by
/// compare-and-swap.
pub fn Store(comptime B: type) type {
    contract_b.assertBackend(B);
    return struct {
        const Self = @This();

        backend: *B,
        name: []const u8,
        /// The commit loaded, for the swap.
        tip: ?Oid = null,
        /// Its state as `serialize` writes it, and its `lastrun` and
        /// `listed`: a save that differs in nothing else writes nothing.
        base: ?[]const u8 = null,
        base_run: i64 = 0,
        base_listed: i64 = 0,

        pub const Error = B.Error || error{ RefConflict, OutOfMemory, InvalidMirrorName };

        pub fn init(backend: *B, name: []const u8) Error!Self {
            if (!validName(name)) return error.InvalidMirrorName;
            return .{ .backend = backend, .name = name };
        }

        pub fn validName(name: []const u8) bool {
            if (name.len == 0 or name.len > max_name) return false;
            if (name[0] == '.' or name[0] == '-') return false;
            for (name) |c| switch (c) {
                'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.' => {},
                else => return false,
            };
            return !std.mem.endsWith(u8, name, ".lock") and std.mem.find(u8, name, "..") == null;
        }

        /// `refs/issuez-mirror/<name>`.
        pub fn refName(self: Self, arena: Allocator) Allocator.Error![]const u8 {
            return std.fmt.allocPrint(arena, "{s}{s}", .{ ref_prefix, self.name });
        }

        /// Null when there is none, or it doesn't parse (then the run
        /// rebuilds it; `damaged` says so).
        pub fn load(self: *Self, arena: Allocator, damaged: ?*bool) Error!?State {
            const tip = (try self.backend.resolveRef(try self.refName(arena))) orelse return null;
            self.tip = tip;
            const st = (try stateAt(B, arena, self.backend, tip)) orelse {
                if (damaged) |d| d.* = true;
                return null;
            };
            self.base = try st.serialize(arena);
            self.base_run = st.last_run;
            self.base_listed = st.listed;
            return st;
        }

        /// A commit on the loaded one; RefConflict when another run moved
        /// the ref meanwhile. Nothing when `s` is the loaded state but for
        /// `lastrun` and `listed`: a run that changed nothing leaves the ref
        /// where it was, so `lastrun` is when a run last changed something.
        pub fn save(
            self: *Self,
            arena: Allocator,
            s: *const State,
            who: contract_b.Identity,
            message: []const u8,
        ) Error!void {
            if (self.base) |base| {
                var probe = s.*;
                probe.last_run = self.base_run;
                probe.listed = self.base_listed;
                if (std.mem.eql(u8, base, try probe.serialize(arena))) return;
            }
            const text = try s.serialize(arena);
            const parents: []const Oid = if (self.tip) |t| &.{t} else &.{};
            const oid = try commitState(B, arena, self.backend, text, parents, who, message);
            const name = try self.refName(arena);
            try self.backend.updateRefs(&.{.{
                .name = name,
                .op = if (self.tip) |t|
                    .{ .update = .{ .new = oid, .old = t } }
                else
                    .{ .create = oid },
            }});
            self.tip = oid;
            self.base = text;
            self.base_run = s.last_run;
            self.base_listed = s.listed;
        }

        /// The commits a run made since `since` (the ref's tip when it
        /// began) as one: its parent `since`, its tree the last one's, its
        /// message `subject` and theirs. A run checkpoints after each part
        /// (a run that stops goes on from there); what is pushed is one
        /// commit per run. Back to `since` when the run changed nothing in
        /// the end; RefConflict when another moved the ref meanwhile.
        pub fn squash(
            self: *Self,
            arena: Allocator,
            since: ?Oid,
            who: contract_b.Identity,
            subject: []const u8,
        ) Error!void {
            const name = try self.refName(arena);
            const tip = (try self.backend.resolveRef(name)) orelse return;
            if (since) |s| if (s.eql(tip)) return;
            const format = self.backend.objectFormat();
            var subjects: std.ArrayList(u8) = .empty;
            var tree: ?Oid = null;
            var at: ?Oid = tip;
            var steps: usize = 0;
            while (at) |oid| : (steps += 1) {
                if (since) |s| if (s.eql(oid)) break;
                // Not a run's own chain (another host's, fetched): leave it.
                if (steps == 64) return;
                const obj = (try self.backend.readObject(arena, oid)) orelse return;
                const c = object.Commit.parse(arena, format, obj.data) catch return;
                if (tree == null) tree = c.tree;
                const line = std.mem.sliceTo(c.message, '\n');
                try subjects.insertSlice(arena, 0, try std.fmt.allocPrint(arena, "{s}\n", .{line}));
                at = if (c.parents.len > 0) c.parents[0] else null;
            } else if (since != null) return; // `since` isn't below the tip.
            if (steps <= 1) return;
            const parents: []const Oid = if (since) |s| &.{s} else &.{};
            if (since) |s| {
                const obj = (try self.backend.readObject(arena, s)) orelse return;
                const c = object.Commit.parse(arena, format, obj.data) catch return;
                if (c.tree.eql(tree.?)) {
                    try self.backend.updateRefs(&.{.{
                        .name = name,
                        .op = .{ .update = .{ .new = s, .old = tip } },
                    }});
                    self.tip = s;
                    return;
                }
            }
            const message = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{
                subject, subjects.items,
            });
            const commit: object.Commit = .{
                .tree = tree.?,
                .parents = parents,
                .author = who.author,
                .committer = who.committer,
                .message = message,
            };
            const oid = try self.backend.writeObject(.commit, try commit.serializeAlloc(arena));
            try self.backend.updateRefs(&.{.{
                .name = name,
                .op = .{ .update = .{ .new = oid, .old = tip } },
            }});
            self.tip = oid;
        }
    };
}

/// The state a commit holds; null when it doesn't parse.
fn stateAt(comptime B: type, arena: Allocator, backend: *B, tip: Oid) !?State {
    const commit_obj = (try backend.readObject(arena, tip)) orelse return null;
    if (commit_obj.kind != .commit) return null;
    const format = backend.objectFormat();
    const c = object.Commit.parse(arena, format, commit_obj.data) catch return null;
    const tree_obj = (try backend.readObject(arena, c.tree)) orelse return null;
    const entries = object.Tree.parse(arena, format, tree_obj.data) catch return null;
    for (entries) |e| if (std.mem.eql(u8, e.name, "state")) {
        const blob = (try backend.readObject(arena, e.oid)) orelse return null;
        return State.parse(arena, blob.data) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidState => return null,
        };
    };
    return null;
}

fn commitState(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    text: []const u8,
    parents: []const Oid,
    who: contract_b.Identity,
    message: []const u8,
) !Oid {
    const blob = try backend.writeObject(.blob, text);
    const tree_data = try object.Tree.serializeAlloc(arena, &.{.{ .name = "state", .oid = blob }});
    const c: object.Commit = .{
        .tree = try backend.writeObject(.tree, tree_data),
        .parents = parents,
        .author = who.author,
        .committer = who.committer,
        .message = message,
    };
    return backend.writeObject(.commit, try c.serializeAlloc(arena));
}

/// The state after two hosts ran at once: theirs, and of ours what the
/// forge's issues don't show again: images, creates begun, accounts,
/// people, and what was hidden, moved away or kept apart. The next run
/// lists every issue for the rest (`relist`, also with `incremental`):
/// their snapshots of links and reactions miss what ours wrote, which no
/// listing of changes shows again.
fn combined(arena: Allocator, ours: State, theirs: State) Allocator.Error!State {
    var s = theirs;
    s.cursor = @min(ours.cursor, theirs.cursor);
    s.listed = if (ours.listed == 0 or theirs.listed == 0) 0 else @min(ours.listed, theirs.listed);
    s.full = 0;
    s.relist = true;
    s.no_duplicate = ours.no_duplicate or theirs.no_duplicate;
    if (s.account == null) s.account = ours.account;
    if (ours.account) |a| if (!s.trusts(a)) try s.trusted.append(arena, a);
    for (ours.trusted.items) |a| if (!s.trusts(a)) try s.trusted.append(arena, a);
    for (ours.gone.items) |n| if (!s.isGone(n)) try s.gone.append(arena, n);
    for (ours.hidden.items) |id| if (!s.isHidden(id)) try s.hidden.append(arena, id);
    for (ours.apart.items) |p| {
        if (!s.isApart(p.number, p.uuid)) try s.apart.append(arena, p);
    }
    var proposals: std.ArrayList(Pair) = .empty;
    for (theirs.proposals.items) |p| {
        if (!s.isApart(p.number, p.uuid)) try proposals.append(arena, p);
    }
    s.proposals = proposals;
    for (ours.pending.items) |p| {
        if (s.find(p.uuid) == null and s.pendingFor(p.uuid) == null) try s.pending.append(arena, p);
    }
    for (ours.images.items) |m| {
        for (s.images.items) |x| {
            if (std.mem.eql(u8, x.uuid, m.uuid) and std.mem.eql(u8, x.url, m.url)) break;
        } else try s.images.append(arena, m);
    }
    for (ours.refused_images.items) |u| {
        if (!s.refusedImage(u)) try s.refused_images.append(arena, u);
    }
    for (ours.people.items) |p| {
        for (s.people.items) |x| {
            if (std.mem.eql(u8, x.login, p.login)) break;
        } else try s.people.append(arena, p);
    }
    return s;
}

/// The commit that has both ours and theirs: the one that is ahead, or a
/// new one on top of both. Null when they are of different repositories.
fn together(comptime B: type, arena: Allocator, backend: *B, ours: Oid, theirs: Oid) !?Oid {
    if (ours.eql(theirs) or try backend.isAncestor(theirs, ours)) return ours;
    if (try backend.isAncestor(ours, theirs)) return theirs;
    // One that doesn't parse is no state: the other.
    const a = (try stateAt(B, arena, backend, ours)) orelse return theirs;
    const b = (try stateAt(B, arena, backend, theirs)) orelse a;
    const same = std.ascii.eqlIgnoreCase(a.url, b.url) and std.ascii.eqlIgnoreCase(a.host, b.host);
    if (!same) return null;
    const text = try (try combined(arena, a, b)).serialize(arena);
    const who = try backend.identity(arena);
    const message = "Mirror states of two hosts\n";
    return try commitState(B, arena, backend, text, &.{ theirs, ours }, who, message);
}

fn setRef(comptime B: type, backend: *B, name: []const u8, old: ?Oid, new: Oid) !void {
    const op: contract_b.RefUpdate.Op = if (old) |o|
        .{ .update = .{ .new = new, .old = o } }
    else
        .{ .create = new };
    try backend.updateRefs(&.{.{ .name = name, .op = op }});
}

/// Where `fetchAside` puts the remote's states.
/// Where the remote's states are fetched to.
pub fn asidePrefix(arena: Allocator, remote: []const u8) ![]const u8 {
    const sync = @import("../engine/sync.zig");
    const named = contract_b.isValidRemoteName(remote);
    const key = if (named) remote else try sync.remoteKey(arena, remote);
    return std.fmt.allocPrint(arena, "refs/issuez-sync/{s}/mirror/", .{key});
}

fn fetchAside(comptime B: type, arena: Allocator, backend: *B, remote: []const u8) ![]const u8 {
    try backend.fetch(arena, remote, &.{try fetchSpec(arena, remote)}, .{ .prune = true });
    return asidePrefix(arena, remote);
}

/// The refspec that fetches the remote's states aside: for a fetch that
/// brings them with the issues (`fetchStates`' `fetched`).
pub fn fetchSpec(arena: Allocator, remote: []const u8) ![]const u8 {
    const aside = try asidePrefix(arena, remote);
    return std.fmt.allocPrint(arena, "+{s}*:{s}*", .{ ref_prefix, aside });
}

/// The remote's mirror states, before a run and after its issues are
/// merged: fetched aside, and taken where they are ahead of ours. Where
/// another host ran meanwhile, both are brought `together`. `fetched`:
/// the issues' fetch brought them aside already (`fetchSpec`).
pub fn fetchStates(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    remote: []const u8,
    fetched: bool,
) !usize {
    const aside = if (fetched)
        try asidePrefix(arena, remote)
    else
        try fetchAside(B, arena, backend, remote);
    var taken: usize = 0;
    for (try backend.listRefs(arena, aside)) |e| {
        const local = try std.fmt.allocPrint(arena, "{s}{s}", .{ ref_prefix, e.name[aside.len..] });
        const ours = try backend.resolveRef(local);
        const new = if (ours) |o|
            (try together(B, arena, backend, o, e.oid)) orelse continue
        else
            e.oid;
        if (ours) |o| if (o.eql(new)) continue;
        try setRef(B, backend, local, ours, new);
        taken += 1;
    }
    return taken;
}

const push_tries = 3;

/// Ours to the remote after a run, fast-forward only. Where another host
/// ran meanwhile, both `together` go there; ours stays here until the next
/// run has merged that host's issues too (`fetchStates`). The names of
/// those still refused, after `push_tries`.
pub fn pushStates(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    remote: []const u8,
    names: []const []const u8,
) ![]const []const u8 {
    var specs: std.ArrayList([]const u8) = .empty;
    const seen = try asidePrefix(arena, remote);
    for (names) |n| {
        // A mirror whose first run hasn't got far has no state yet.
        const ref = try std.fmt.allocPrint(arena, "{s}{s}", .{ ref_prefix, n });
        const ours = (try backend.resolveRef(ref)) orelse continue;
        // As the remote had it when fetched: nothing to push (a push
        // costs a connection, and runs the hooks).
        const at = try std.fmt.allocPrint(arena, "{s}{s}", .{ seen, n });
        if (try backend.resolveRef(at)) |t| if (t.eql(ours)) continue;
        try specs.append(arena, try std.fmt.allocPrint(arena, "{s}:{s}", .{ ref, ref }));
    }
    var tries: usize = 1;
    while (specs.items.len > 0) : (tries += 1) {
        const r = try backend.push(arena, remote, specs.items, .{});
        var refused: std.ArrayList([]const u8) = .empty;
        for (r.refs) |p| if (p.status == .rejected) try refused.append(arena, p.name);
        if (refused.items.len == 0) break;
        if (tries == push_tries) return refused.items;
        const aside = try fetchAside(B, arena, backend, remote);
        specs.clearRetainingCapacity();
        for (refused.items) |ref| {
            const at = try std.fmt.allocPrint(arena, "{s}{s}", .{ aside, ref[ref_prefix.len..] });
            const ours = (try backend.resolveRef(ref)) orelse continue;
            const theirs = try backend.resolveRef(at);
            const new = if (theirs) |t|
                (try together(B, arena, backend, ours, t)) orelse return refused.items
            else
                ours;
            try setRef(B, backend, at, theirs, new);
            try specs.append(arena, try std.fmt.allocPrint(arena, "{s}:{s}", .{ at, ref }));
        }
    }
    return &.{};
}

const testing = std.testing;

test "state: round trip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var s: State = .{ .url = "forgejo:acme/app", .host = "codeberg.org", .cursor = 42 };
    s.last_run = 99;
    s.listed = 98;
    s.full = 50;
    s.relist = true;
    try s.gone.append(a, 7);
    s.account = .{ .login = "mirror-bot", .id = 900 };
    try s.addPending(a, .{
        .uuid = "8a1c0000-0000-4000-8000-000000000001",
        .since = 7,
        .account = s.account,
    });
    try s.put(a, .{
        .uuid = "8a1c0000-0000-4000-8000-000000000002",
        .number = 12,
        .id = 4711,
        .title = fingerprint("Crash"),
        .body = fingerprint(""),
        .state = .closed,
        .reason = .not_planned,
        .labels = &.{ "help wanted", "a%b", "" },
        .left_labels = &.{"help wanted"},
        .assignees = &.{"ada"},
        .milestone = "v 1",
        .refused = &.{"eve"},
        .updated = 1234,
        .remote_comments = 2,
        .hub_reactions = fingerprint("+1 ada"),
        .comments = &.{.{ .oid = "0123abcd", .id = 990001, .body = fingerprint("hi") }},
    });
    try s.put(a, .{
        .uuid = "8a1c0000-0000-4000-8000-000000000003",
        .number = 13,
        .title = fingerprint("x"),
        .body = fingerprint("y"),
    });
    try s.putRelations(a, .{ .number = 12, .updated = 5, .count = 3, .blocked_by = &.{ 3, 4 } });
    try s.putRelations(a, .{ .number = 13, .children = &.{12} });
    try s.images.append(a, .{ .uuid = "5b0c", .url = "https://x.org/a b.png" });
    try s.refused_images.append(a, "https://x.org/big.png");
    try s.putPerson(a, .{ .login = "bob", .email = "bob@example.org" });
    try s.putPerson(a, .{ .login = "ada", .email = "ada@old.example" });
    try s.putPerson(a, .{ .login = "ada", .email = "Ada@Example.org" });
    try s.milestones.append(a, .{
        .uuid = "5d2e0000-0000-4000-8000-000000000001",
        .id = 3,
        .title = "v 1",
        .description = fingerprint(""),
        .due = "2026-12-01",
        .state = .closed,
    });
    const text = try s.serialize(a);
    var back = try State.parse(a, text);
    try testing.expectEqualStrings(text, try back.serialize(a));
    try testing.expectEqual(@as(u64, 4), back.relationsOf(12).?.blocked_by[1]);
    try testing.expectEqual(@as(?u32, null), back.relationsOf(13).?.count);
    try testing.expectEqual(@as(usize, 0), back.relationsOf(13).?.blocked_by.len);
    const i = back.find("8a1c0000-0000-4000-8000-000000000002").?;
    // Sets come back sorted.
    try testing.expectEqualStrings("", i.labels[0]);
    try testing.expectEqualStrings("a%b", i.labels[1]);
    try testing.expectEqualStrings("help wanted", i.labels[2]);
    try testing.expectEqualStrings("help wanted", i.left_labels[0]);
    try testing.expectEqualStrings("v 1", i.milestone.?);
    try testing.expectEqual(ic.StateReason.not_planned, i.reason.?);
    try testing.expectEqual(@as(u64, 990001), i.comment("0123abcd").?.id);
    try testing.expectEqualStrings(&fingerprint("+1 ada"), &i.hub_reactions.?);
    try testing.expectEqualStrings("ada", back.loginOf("ada@example.org").?);
    try testing.expect(back.loginOf("ada@old.example") == null);
    try testing.expectEqual(@as(i64, 98), back.listed);
    try testing.expectEqual(@as(i64, 50), back.full);
    try testing.expect(back.relist);
    const plain = back.find("8a1c0000-0000-4000-8000-000000000003").?;
    try testing.expectEqual(@as(?u64, null), plain.id);
    try testing.expectEqual(@as(usize, 1), back.pending.items.len);
    for ([_][]const u8{
        "", "issuez-mirror 2\n", "issuez-mirror 1\n title x\n",
    }) |bad|
        try testing.expectError(error.InvalidState, State.parse(a, bad));
}

test "state: keys a later version writes are skipped, the rest kept" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = version_line ++ "\n" ++
        "url forgejo:acme/app\n" ++
        "newthing 1 2 3\n" ++
        " nested under it\n" ++
        "issue 8a1c 7 0\n" ++
        " title 00000000000000000000000000000000\n" ++
        " newfield x\n" ++
        " comment abcd 9 11111111111111111111111111111111" ++
        " 22222222222222222222222222222222 extra\n";
    const s = try State.parse(a, text);
    try testing.expectEqualStrings("forgejo:acme/app", s.url);
    try testing.expectEqual(@as(usize, 1), s.issues.items.len);
    try testing.expectEqual(@as(u64, 7), s.issues.items[0].number);
    try testing.expectEqual(@as(usize, 1), s.issues.items[0].comments.len);
    // A different version line still isn't read.
    try testing.expectError(error.InvalidState, State.parse(a, "issuez-mirror 2\n"));
}

test "state: built in any order, the same bytes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const one: Issue = .{
        .uuid = "8a1c0000-0000-4000-8000-000000000001",
        .number = 12,
        .title = fingerprint("a"),
        .body = fingerprint("b"),
        .labels = &.{ "ui", "bug" },
        .assignees = &.{ "bob", "ada" },
        .reactions = &.{
            .{ .comment = 5, .content = "+1", .login = "ada" },
            .{ .comment = 0, .content = "heart", .login = "bob" },
        },
    };
    var two = one;
    two.uuid = "8a1c0000-0000-4000-8000-000000000002";
    two.number = 3;
    var x: State = .{ .url = "github:acme/app", .host = "github.com" };
    try x.put(a, one);
    try x.put(a, two);
    try x.putRelations(a, .{ .number = 12, .blocked_by = &.{ 9, 3 } });
    try x.putRelations(a, .{ .number = 3 });
    try x.images.append(a, .{ .uuid = "b", .url = "https://x/b" });
    try x.images.append(a, .{ .uuid = "a", .url = "https://x/a" });
    try x.addPending(a, .{ .uuid = "8a1c0000-0000-4000-8000-00000000000f", .since = 1 });
    try x.addPending(a, .{ .uuid = "8a1c0000-0000-4000-8000-00000000000e", .since = 2 });

    var y: State = .{ .url = "github:acme/app", .host = "github.com" };
    var one_y = one;
    one_y.labels = &.{ "bug", "ui" };
    one_y.assignees = &.{ "ada", "bob" };
    one_y.reactions = &.{ one.reactions[1], one.reactions[0] };
    try y.put(a, two);
    try y.put(a, one_y);
    try y.putRelations(a, .{ .number = 3 });
    try y.putRelations(a, .{ .number = 12, .blocked_by = &.{ 3, 9 } });
    try y.images.append(a, .{ .uuid = "a", .url = "https://x/a" });
    try y.images.append(a, .{ .uuid = "b", .url = "https://x/b" });
    try y.addPending(a, .{ .uuid = "8a1c0000-0000-4000-8000-00000000000e", .since = 2 });
    try y.addPending(a, .{ .uuid = "8a1c0000-0000-4000-8000-00000000000f", .since = 1 });

    try testing.expectEqualStrings(try x.serialize(a), try y.serialize(a));
    // The state itself is left as it was.
    try testing.expectEqual(@as(u64, 12), x.issues.items[0].number);
}

test "combined: theirs, and of ours what no listing shows again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const done = "8a1c0000-0000-4000-8000-000000000001";
    const begun = "8a1c0000-0000-4000-8000-000000000002";
    const bot: ic.User = .{ .login = "bot", .id = 1 };
    const me: ic.User = .{ .login = "me", .id = 2 };
    const old: ic.User = .{ .login = "old", .id = 3 };
    var ours: State = .{ .cursor = 5, .listed = 9, .full = 8, .account = me, .no_duplicate = true };
    try ours.trusted.append(a, old);
    for ([_][]const u8{ done, begun }) |id| try ours.addPending(a, .{ .uuid = id, .since = 4 });
    try ours.images.append(a, .{ .uuid = "x", .url = "https://f/x" });
    try ours.images.append(a, .{ .uuid = "y", .url = "https://f/y" });
    try ours.refused_images.append(a, "https://f/z");
    try ours.gone.append(a, 7);
    try ours.hidden.append(a, 70);
    try ours.apart.append(a, .{ .number = 3, .uuid = done });
    try ours.people.append(a, .{ .login = "ada", .email = "ada@acme.org" });
    var theirs: State = .{ .cursor = 6, .listed = 12, .full = 11, .account = bot };
    try theirs.put(a, .{
        .uuid = done,
        .number = 12,
        .title = fingerprint("Theirs"),
        .body = fingerprint(""),
    });
    try theirs.images.append(a, .{ .uuid = "x", .url = "https://f/x" });
    try theirs.proposals.append(a, .{ .number = 3, .uuid = done });
    try theirs.proposals.append(a, .{ .number = 4, .uuid = begun });

    const s = try combined(a, ours, theirs);
    try testing.expect(s.account.?.sameAccount(bot));
    try testing.expect(s.trusts(bot) and s.trusts(me) and s.trusts(old));
    try testing.expectEqual(@as(u64, 12), s.find(done).?.number);
    // Theirs made the one; the other is still looked for.
    try testing.expect(s.pendingFor(done) == null and s.pendingFor(begun) != null);
    try testing.expectEqual(@as(usize, 2), s.images.items.len);
    try testing.expectEqualStrings("https://f/y", s.imageUrl("y").?);
    try testing.expect(s.refusedImage("https://f/z") and s.isGone(7) and s.isHidden(70));
    try testing.expectEqualStrings("ada", s.loginOf("ada@acme.org").?);
    try testing.expect(s.no_duplicate);
    // Kept apart here: not proposed again.
    try testing.expect(s.isApart(3, done) and !s.proposed(done) and s.proposed(begun));
    // The next run lists every issue.
    try testing.expectEqual(@as(i64, 5), s.cursor);
    // Or since the earlier listing, for a run that only lists what changed.
    try testing.expectEqual(@as(i64, 0), s.full);
    try testing.expect(s.relist);
    try testing.expectEqual(@as(i64, 9), s.listed);
}

test "store: save, load, compare-and-swap" {
    const TestRepo = @import("../engine/test_repo.zig").TestRepo;
    const GitSim = @import("../backend/GitSim.zig");
    var fx: TestRepo = .{};
    defer fx.deinit();
    const a, const sim, _ = try fx.open(31);
    var store = try Store(GitSim).init(sim, "codeberg");
    try testing.expect(try store.load(a, null) == null);
    const who = try sim.identity(a);
    var s: State = .{ .url = "forgejo:acme/app", .cursor = 5 };
    try store.save(a, &s, who, "Mirror run\n");
    var other = try Store(GitSim).init(sim, "codeberg");
    const loaded = (try other.load(a, null)).?;
    try testing.expectEqual(@as(i64, 5), loaded.cursor);
    s.cursor = 6;
    try store.save(a, &s, who, "Mirror run\n");
    // `other` loaded before that save: its swap fails.
    try testing.expectError(error.RefConflict, other.save(a, &s, who, "Mirror run\n"));
    try testing.expectError(error.InvalidMirrorName, Store(GitSim).init(sim, "a/b"));
    // An export's name for a long path is shortened, and still one per repository.
    const long_a = try ic.Repository.parseUrl(
        "forgejo:git.example-company.internal/platform-team/infrastructure-automation",
    );
    var long_b = long_a;
    long_b.name = "infrastructure-automation2";
    const na = try exportName(a, long_a);
    const nb = try exportName(a, long_b);
    try testing.expect(na.len <= max_name and nb.len <= max_name);
    try testing.expect(!std.mem.eql(u8, na, nb));
    _ = try Store(GitSim).init(sim, na);
}

test "store: nothing changed but lastrun or listed, nothing written; a run's commits as one" {
    const TestRepo = @import("../engine/test_repo.zig").TestRepo;
    const GitSim = @import("../backend/GitSim.zig");
    var fx: TestRepo = .{};
    defer fx.deinit();
    const a, const sim, _ = try fx.open(32);
    const who = try sim.identity(a);
    var store = try Store(GitSim).init(sim, "github");
    const ref = try store.refName(a);
    var s: State = .{ .url = "github:acme/app", .cursor = 5, .last_run = 10 };
    try store.save(a, &s, who, "Mirror pull from github\n");
    const first = (try sim.resolveRef(ref)).?;

    // A later run that changed nothing: the ref stays.
    var again = try Store(GitSim).init(sim, "github");
    var loaded = (try again.load(a, null)).?;
    loaded.last_run = 20;
    loaded.listed = 19;
    try again.save(a, &loaded, who, "Mirror pull from github\n");
    try testing.expect(first.eql((try sim.resolveRef(ref)).?));

    // A run with three parts: one commit on `first`, its tree the last's.
    loaded.cursor = 6;
    try again.save(a, &loaded, who, "Mirror pull from github\n");
    try loaded.gone.append(a, 4);
    try again.save(a, &loaded, who, "Mirror relations\n");
    loaded.cursor = 7;
    try again.save(a, &loaded, who, "Export to github:acme/app: 1 writes\n");
    const last = (try sim.resolveRef(ref)).?;
    try again.squash(a, first, who, "Mirror run, github");
    const tip = (try sim.resolveRef(ref)).?;
    const format = sim.objectFormat();
    const c = try object.Commit.parse(a, format, (try sim.readObject(a, tip)).?.data);
    const l = try object.Commit.parse(a, format, (try sim.readObject(a, last)).?.data);
    try testing.expectEqual(@as(usize, 1), c.parents.len);
    try testing.expect(c.parents[0].eql(first));
    try testing.expect(c.tree.eql(l.tree));
    try testing.expectEqualStrings("Mirror run, github\n\nMirror pull from github\n" ++
        "Mirror relations\nExport to github:acme/app: 1 writes\n", c.message);
    var check = try Store(GitSim).init(sim, "github");
    try testing.expectEqual(@as(i64, 7), (try check.load(a, null)).?.cursor);

    // Changed and changed back: the ref back where the run found it.
    var back = try Store(GitSim).init(sim, "github");
    var st = (try back.load(a, null)).?;
    st.cursor = 8;
    try back.save(a, &st, who, "Mirror pull from github\n");
    st.cursor = 7;
    try back.save(a, &st, who, "Export to github:acme/app: 0 writes\n");
    try back.squash(a, tip, who, "Mirror run, github");
    try testing.expect(tip.eql((try sim.resolveRef(ref)).?));
}
