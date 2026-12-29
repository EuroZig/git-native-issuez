//! Which issues a list, a board or a timeline shows, and in what order:
//! what the TUI and a view of `.gitissuez` filter and sort by.
//!
//! The filter text is words and `key:value` terms, all of which must
//! match; a leading `-` negates a term:
//!
//!     login bug label:ui -label:wontfix @ada p:high is:blocked
//!
//! Plain words match the title (ignoring ASCII case), an ID prefix or a
//! label. Keys: `label:`/`l:`, `assignee:`/`a:`/`@`, `priority:`/`p:`,
//! `state:`/`s:`, `workflow:`/`w:`, `milestone:`/`m:`, `parent:` (ID
//! prefix), and `is:` with `blocked`, `child`, `root`, `parent`,
//! `unassigned`, `conflict`, `problem`, `unpushed`, `quarantined`, `open`
//! and `done` (or `closed`). A term with a value it doesn't know is
//! false, and `problem` says so.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const stableSort = @import("../sort.zig").stable;
const fields_fmt = @import("../format/fields.zig");
const order_mod = @import("order.zig");
const Priority = @import("../format/core.zig").Priority;
const Issue = @import("../model/issue.zig").Issue;
const Projection = @import("projection.zig").Projection;
const Id = @import("store.zig").Id;

/// What a filter reads: the projection over the issues (`Catalog.project`,
/// `store.Snapshot`), and what a remote doesn't have.
pub const Source = struct {
    proj: *const Projection,
    /// By issue ID, for `is:unpushed` and `is:quarantined`
    /// (`Sync.heldBack`); null: they match nothing.
    unpushed: ?*const std.StringHashMapUnmanaged(bool) = null,
    quarantined: ?*const std.StringHashMapUnmanaged(void) = null,

    fn isUnpushed(s: Source, id: []const u8) bool {
        return if (s.unpushed) |m| m.contains(id) else false;
    }

    fn isQuarantined(s: Source, id: []const u8) bool {
        return if (s.quarantined) |m| m.contains(id) else false;
    }
};

pub const Scope = enum {
    open,
    done,
    all,

    pub fn label(s: Scope) []const u8 {
        return switch (s) {
            .open => "Open",
            .done => "Done",
            .all => "All",
        };
    }
};

pub const SortKey = enum {
    updated,
    created,
    priority,
    title,
    state,
    due,
    start,
    id,
    /// The order set by hand (`X-Rank`): the board's.
    rank,

    pub fn label(k: SortKey) []const u8 {
        return @tagName(k);
    }

    /// The natural order, which reverse flips.
    pub fn order(k: SortKey) []const u8 {
        return switch (k) {
            .updated => "newest first",
            .created => "newest first",
            .priority => "highest first",
            .title => "A to Z",
            .state => "open first, by workflow",
            .due => "earliest first",
            .start => "earliest first",
            .id => "by ID",
            .rank => "your order",
        };
    }
};

pub const Query = struct {
    scope: Scope = .open,
    text: []const u8 = "",
    key: SortKey = .updated,
    /// Flips the key's natural order: newest, highest, A to Z, not done,
    /// earliest due first.
    reverse: bool = false,
    /// Orders the issues equal in `key`, a group. With it, `updated` and
    /// `created` are equal on the same local day.
    then: ?SortKey = null,
    /// Flips `then`'s natural order.
    then_reverse: bool = false,
    /// Seconds the local clock is ahead of UTC: where a day starts.
    utc_offset_s: i32 = 0,
    /// The list shows sub-issues under their parents.
    tree: bool = false,
    /// Only the issues of one milestone, by effective milestone.
    milestone: ?MilestoneScope = null,
    /// Effective milestones to use instead of the projection's: a draft's.
    effective: ?[]const ?[]const u8 = null,
};

pub const MilestoneScope = union(enum) {
    id: Id,
    /// Issues with no effective milestone.
    none,

    pub fn eql(a: MilestoneScope, b: MilestoneScope) bool {
        return switch (a) {
            .none => b == .none,
            .id => |x| b == .id and x.eql(b.id.slice()),
        };
    }

    pub fn holds(m: MilestoneScope, snap: Source, i: u32) bool {
        return m.holdsIn(snap.proj.milestone, i);
    }

    pub fn holdsIn(m: MilestoneScope, effective: []const ?[]const u8, i: u32) bool {
        const eff = effective[i];
        return switch (m) {
            .none => eff == null,
            .id => |id| if (eff) |e| id.eql(e) else false,
        };
    }
};

/// No milestone link of its own: it has its parent's, if any.
pub fn followsParent(snap: Source, i: u32) bool {
    const ext = &snap.proj.issues[i];
    return fields_fmt.MilestoneMode.of(
        ext.milestone_mode,
        .{ .has_id = ext.milestone_id != null, .has_parent = snap.proj.parent[i] != none },
    ) == .inherit;
}

/// Its milestone is its parent's: no link of its own.
pub fn inherits(snap: Source, i: u32) bool {
    return followsParent(snap, i) and snap.proj.milestone[i] != null;
}

fn shown(snap: Source, i: u32, q: Query, terms: []const Term) bool {
    if (q.milestone) |m| if (!m.holdsIn(q.effective orelse snap.proj.milestone, i)) return false;
    return matches(snap, i, q.scope, terms);
}

/// A list row. `context` rows don't match but have a descendant that does.
pub const Row = struct {
    issue: u32,
    depth: u8 = 0,
    context: bool = false,
    /// In the query's milestone through its parent, not by its own link.
    inherited: bool = false,
};

const none = std.math.maxInt(u32);
/// Deeper than this is drawn at this depth.
pub const max_depth = 32;
const max_terms = 32;

const Term = struct {
    negate: bool,
    key: Key,
    value: []const u8,

    const Key = enum { word, label, assignee, priority, state, workflow, milestone, parent, is };
};

/// What `is:` takes.
const Is = enum {
    blocked,
    child,
    root,
    parent,
    unassigned,
    conflict,
    problem,
    unpushed,
    quarantined,
    open,
    done,
    closed,
};

/// The enum's value of that name, in any case.
fn known(comptime E: type, v: []const u8) ?E {
    for (std.enums.values(E)) |x| if (std.ascii.eqlIgnoreCase(@tagName(x), v)) return x;
    return null;
}

/// `E`'s names, as a message lists them.
fn namesOf(comptime E: type) []const u8 {
    const text = comptime blk: {
        var out: []const u8 = "";
        for (std.enums.values(E), 0..) |x, n| out = out ++ (if (n > 0) ", " else "") ++
            @tagName(x);
        break :blk out;
    };
    return text;
}

/// What is wrong with the filter text: a term that can match nothing, or
/// more than are read; null when nothing is. Formatted into `buf`, of
/// `problem_max` for a value of some length. A word with a colon that is
/// no key stays a word: titles have them.
pub fn problem(buf: []u8, text: []const u8) ?[]const u8 {
    var terms_buf: [max_terms]Term = undefined;
    for (parseTerms(text, &terms_buf)) |t| {
        const want = switch (t.key) {
            .is => if (known(Is, t.value) == null) namesOf(Is) else continue,
            // Empty: without one.
            .priority => if (t.value.len > 0 and known(Priority, t.value) == null)
                namesOf(Priority)
            else
                continue,
            else => continue,
        };
        return std.fmt.bufPrint(
            buf,
            "unknown {t}:{s}, try {s}",
            .{ t.key, t.value, want },
        ) catch "unknown filter term";
    }
    var it = std.mem.tokenizeAny(u8, text, " \t");
    var count: usize = 0;
    while (it.next()) |_| count += 1;
    if (count > max_terms) return std.fmt.comptimePrint(
        "only the first {d} filter terms count",
        .{max_terms},
    );
    return null;
}

/// Room for `problem`'s message.
pub const problem_max = 256;

fn parseTerms(text: []const u8, out: *[max_terms]Term) []const Term {
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, text, " \t");
    while (it.next()) |raw| {
        if (n == max_terms) break;
        var tok = raw;
        const negate = tok.len > 1 and tok[0] == '-';
        if (negate) tok = tok[1..];
        var term: Term = .{ .negate = negate, .key = .word, .value = tok };
        if (tok.len > 1 and tok[0] == '@') {
            term.key = .assignee;
            term.value = tok[1..];
        } else if (std.mem.findScalar(u8, tok, ':')) |colon| {
            const k = tok[0..colon];
            const map = [_]struct { []const u8, Term.Key }{
                .{ "label", .label },         .{ "l", .label },
                .{ "assignee", .assignee },   .{ "a", .assignee },
                .{ "priority", .priority },   .{ "p", .priority },
                .{ "state", .state },         .{ "s", .state },
                .{ "workflow", .workflow },   .{ "w", .workflow },
                .{ "milestone", .milestone }, .{ "m", .milestone },
                .{ "parent", .parent },       .{ "is", .is },
            };
            for (map) |entry| if (std.ascii.eqlIgnoreCase(k, entry[0])) {
                term.key = entry[1];
                term.value = tok[colon + 1 ..];
                break;
            };
        }
        out[n] = term;
        n += 1;
    }
    return out[0..n];
}

/// Whether the filter text asks what a remote has (`is:unpushed`,
/// `is:quarantined`), so needs a `Source` that knows.
pub fn asksRemote(text: []const u8) bool {
    var buf: [max_terms]Term = undefined;
    for (parseTerms(text, &buf)) |t| {
        if (t.key != .is) continue;
        const is = known(Is, t.value) orelse continue;
        if (is == .unpushed or is == .quarantined) return true;
    }
    return false;
}

/// A likely typo in the filter text that only the issues show: a value no
/// issue has (`label:bgu`), negated or not, or a word like `labl:bug` that
/// none has either. A hint, not a problem: `label:bug` is fine before the
/// first bug. Null when there is none. In `buf`, of `problem_max`.
pub fn hint(buf: []u8, snap: Source, text: []const u8) ?[]const u8 {
    var terms_buf: [max_terms]Term = undefined;
    for (parseTerms(text, &terms_buf)) |t| {
        if (t.value.len == 0) continue;
        switch (t.key) {
            // Their values are known; none in conflict is no typo.
            .is, .priority => continue,
            else => {},
        }
        const found = for (snap.proj.issues, 0..) |issue, i| {
            if (!issue.deleted and termMatches(snap, @intCast(i), t)) break true;
        } else false;
        if (found) continue;
        if (t.key == .word) {
            const meant = keyMeant(Term.Key, t.value) orelse continue;
            const value = t.value[std.mem.findScalar(u8, t.value, ':').? + 1 ..];
            const takes = switch (meant) {
                .is => known(Is, value) != null,
                .priority => known(Priority, value) != null,
                else => true,
            };
            if (!takes) continue;
            return std.fmt.bufPrint(
                buf,
                "no issue has {s}, did you mean {t}:{s}?",
                .{ t.value, meant, value },
            ) catch "no issue has a word of the filter";
        }
        if (existsUnused(snap.proj, t)) continue;
        const near = nearestValue(snap.proj, t) orelse return std.fmt.bufPrint(
            buf,
            "no issue has {t}:{s}",
            .{ t.key, t.value },
        ) catch "no issue has a term of the filter";
        return std.fmt.bufPrint(
            buf,
            "no issue has {t}:{s}, did you mean {t}:{s}?",
            .{ t.key, t.value, t.key, near },
        ) catch "no issue has a term of the filter";
    }
    return null;
}

/// Internal: the key of `Keys` that the word `labl:bug` nearly has; null
/// without a colon, a value or such a key. `word` is no key.
pub fn keyMeant(comptime Keys: type, word: []const u8) ?Keys {
    const colon = std.mem.findScalar(u8, word, ':') orelse return null;
    if (colon + 1 == word.len) return null;
    var near: Nearest = .to(word[0..colon]);
    for (std.enums.values(Keys)) |k| if (k != .word) near.offer(@tagName(k));
    return std.meta.stringToEnum(Keys, near.best orelse return null);
}

/// There is one, though no issue is in it: a milestone, a configured
/// workflow state, a state git issue has, an issue without sub-issues.
fn existsUnused(proj: *const Projection, t: Term) bool {
    const eq = std.ascii.eqlIgnoreCase;
    switch (t.key) {
        .milestone => for (proj.options.milestones orelse &.{}) |m| {
            if (containsIgnoreCase(m.name, t.value)) return true;
        },
        .workflow => for (proj.options.workflow) |w| if (eq(w, t.value)) return true,
        .state => {
            for (base_states) |x| if (eq(x, t.value)) return true;
            for (proj.options.done_states) |x| if (eq(x, t.value)) return true;
        },
        .parent => for (proj.issues) |issue| {
            if (!issue.deleted and std.mem.startsWith(u8, issue.id, t.value)) return true;
        },
        else => {},
    }
    return false;
}

const base_states = [_][]const u8{ "open", "closed", "done" };

/// The value there is that `t`'s nearly is.
fn nearestValue(proj: *const Projection, t: Term) ?[]const u8 {
    var near: Nearest = .to(t.value);
    switch (t.key) {
        .milestone => for (proj.options.milestones orelse &.{}) |m| near.offer(m.name),
        .workflow => for (proj.options.workflow) |w| near.offer(w),
        .state => {
            for (base_states) |x| near.offer(x);
            for (proj.options.done_states) |x| near.offer(x);
        },
        else => {},
    }
    for (proj.issues) |issue| {
        if (issue.deleted) continue;
        switch (t.key) {
            .label => for (issue.labels) |l| near.offer(l),
            .milestone => if (issue.milestone) |m| near.offer(m),
            .workflow => if (issue.workflow) |w| near.offer(w),
            .state => near.offer(issue.state.text()),
            // An email's part, an ID's start: nothing to be near to.
            else => return null,
        }
    }
    return near.best;
}

/// The candidate a typo or two away from a word, ignoring ASCII case; the
/// first of the nearest.
const Nearest = struct {
    word: []const u8,
    best: ?[]const u8 = null,
    /// Nearer than this is near.
    under: usize,

    fn to(word: []const u8) Nearest {
        return .{ .word = word, .under = switch (word.len) {
            0, 1 => 0,
            2...4 => 2,
            else => 3,
        } };
    }

    fn offer(n: *Nearest, candidate: []const u8) void {
        // A term ends at a space: one with a space can't be typed.
        if (std.mem.findAny(u8, candidate, " \t") != null) return;
        const d = typos(n.word, candidate) orelse return;
        if (d >= n.under) return;
        n.under = d;
        n.best = candidate;
    }
};

const max_typo_len = 64;

/// How many letters added, left out, changed or swapped with the next make
/// `a` into `b`; null for long ones.
fn typos(a: []const u8, b: []const u8) ?usize {
    if (a.len > max_typo_len or b.len > max_typo_len) return null;
    const Costs = [max_typo_len + 1]usize;
    var before: Costs = undefined;
    var last: Costs = undefined;
    var row: Costs = undefined;
    for (last[0 .. b.len + 1], 0..) |*x, j| x.* = j;
    for (a, 1..) |ca, i| {
        row[0] = i;
        for (b, 1..) |cb, j| {
            const same = std.ascii.toLower(ca) == std.ascii.toLower(cb);
            var d = @min(last[j] + 1, row[j - 1] + 1, last[j - 1] + @intFromBool(!same));
            if (i > 1 and j > 1 and
                std.ascii.toLower(ca) == std.ascii.toLower(b[j - 2]) and
                std.ascii.toLower(a[i - 2]) == std.ascii.toLower(cb))
                d = @min(d, before[j - 2] + 1);
            row[j] = d;
        }
        before = last;
        last = row;
    }
    return last[b.len];
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    return std.ascii.findIgnoreCase(haystack, needle) != null;
}

fn termMatches(snap: Source, i: u32, t: Term) bool {
    const issue = snap.proj.issues[i];
    const v = t.value;
    return switch (t.key) {
        .word => containsIgnoreCase(issue.title, v) or std.mem.startsWith(u8, issue.id, v) or
            for (issue.labels) |l| {
                if (containsIgnoreCase(l, v)) break true;
            } else false,
        .label => for (issue.labels) |l| {
            if (std.ascii.eqlIgnoreCase(l, v)) break true;
        } else false,
        .assignee => blk: {
            const a = issue.field("Assignee") orelse "";
            break :blk if (v.len == 0) a.len == 0 else containsIgnoreCase(a, v);
        },
        .priority => std.ascii.eqlIgnoreCase(issue.field("Priority") orelse "", v),
        .state => std.ascii.eqlIgnoreCase(issue.state.text(), v) or
            (std.ascii.eqlIgnoreCase(v, "done") and snap.proj.isDone(i)),
        .workflow => std.ascii.eqlIgnoreCase(snap.proj.workflow(i) orelse "", v),
        .milestone => blk: {
            const m = snap.proj.milestoneName(i) orelse "";
            break :blk if (v.len == 0) m.len == 0 else containsIgnoreCase(m, v);
        },
        .parent => snap.proj.parent[i] != none and
            std.mem.startsWith(u8, snap.proj.issues[snap.proj.parent[i]].id, v),
        .is => isMatches(snap, i, v),
    };
}

fn isMatches(snap: Source, i: u32, v: []const u8) bool {
    const proj = snap.proj;
    const issue = proj.issues[i];
    return switch (known(Is, v) orelse return false) {
        .blocked => proj.activelyBlocked(i),
        .child => proj.parent[i] != none,
        .root => proj.parent[i] == none,
        .parent => proj.children[i].len > 0,
        .unassigned => if (issue.field("Assignee")) |a| a.len == 0 else true,
        .conflict => issue.conflicts.len > 0,
        .problem => proj.problemsOf(i).len > 0,
        .unpushed => snap.isUnpushed(issue.id),
        .quarantined => snap.isQuarantined(issue.id),
        .open => !proj.isDone(i),
        .done, .closed => proj.isDone(i),
    };
}

fn inScope(snap: Source, i: u32, scope: Scope) bool {
    if (snap.proj.issues[i].deleted) return false;
    return switch (scope) {
        .open => !snap.proj.isDone(i),
        .done => snap.proj.isDone(i),
        .all => true,
    };
}

pub fn matches(snap: Source, i: u32, scope: Scope, terms: []const Term) bool {
    if (!inScope(snap, i, scope)) return false;
    for (terms) |t| if (termMatches(snap, i, t) == t.negate) return false;
    return true;
}

/// Whether `a` and `b` are in one group: equal in the query's key, as
/// they are compared with a `then`.
pub fn sameGroup(snap: Source, q: Query, a: u32, b: u32) bool {
    return Order.of(snap, q).keyOrder(q.key, a, b) == .eq;
}

/// Whether issues share the key's values: titles, IDs and ranks hardly
/// ever tie, so they make no groups.
fn ties(key: SortKey) bool {
    return switch (key) {
        .priority, .state, .due, .start, .updated, .created => true,
        .title, .id, .rank => false,
    };
}

/// Whether the list and the board show where groups end: with a `then`,
/// by a key issues share.
pub fn grouped(q: Query) bool {
    return q.then != null and !q.tree and ties(q.key);
}

/// Ordered by hand: sorted by rank, or by a key issues share then by
/// rank, in the natural order. Then only within the key's groups.
pub fn byHand(q: Query) bool {
    if (q.key == .rank) return !q.reverse;
    return q.then == .rank and !q.then_reverse and ties(q.key);
}

pub const Range = struct { start: usize, end: usize };

/// Where in `issues`, sorted by `q`, the ones in `i`'s group are; null
/// when none is. Sorted by rank, all of them.
pub fn groupIn(snap: Source, q: Query, issues: []const u32, i: u32) ?Range {
    if (q.key == .rank) return .{ .start = 0, .end = issues.len };
    const start = for (issues, 0..) |x, n| {
        if (sameGroup(snap, q, x, i)) break n;
    } else return null;
    var end = start + 1;
    while (end < issues.len and sameGroup(snap, q, issues[end], i)) end += 1;
    return .{ .start = start, .end = end };
}

/// What the issues of `i`'s group share, for its divider.
pub fn groupName(
    arena: Allocator,
    snap: Source,
    q: Query,
    i: u32,
) Allocator.Error![]const u8 {
    const issue = snap.proj.issues[i];
    const print = std.fmt.allocPrint;
    const day = fields_fmt.Date.fromUnixLocal;
    const off = q.utc_offset_s;
    return switch (q.key) {
        .priority => issue.field("Priority") orelse "no priority",
        .state => if (snap.proj.isDone(i)) "done" else snap.proj.workflow(i) orelse "no state",
        .due => if (issue.due_date) |d| try print(arena, "due {f}", .{d}) else "no due date",
        .start => if (issue.start_date orelse issue.due_date) |d|
            try print(arena, "from {f}", .{d})
        else
            "no dates",
        .updated => try print(arena, "updated {f}", .{day(issue.updated, off)}),
        .created => try print(arena, "created {f}", .{day(issue.created, off)}),
        .title, .id, .rank => "",
    };
}

const Order = struct {
    snap: Source,
    key: SortKey,
    reverse: bool,
    then: ?SortKey = null,
    then_reverse: bool = false,
    utc_offset_s: i32 = 0,

    fn of(snap: Source, q: Query) Order {
        return .{
            .snap = snap,
            .key = q.key,
            .reverse = q.reverse,
            .then = q.then,
            .then_reverse = q.then_reverse,
            .utc_offset_s = q.utc_offset_s,
        };
    }

    /// `.lt`: `a` comes first. The key, then `then`, each in its own
    /// direction; ties in the direction of the last.
    fn compare(o: Order, a: u32, b: u32) std.math.Order {
        const first = o.keyOrder(o.key, a, b);
        if (first != .eq) return flip(first, o.reverse);
        const then = o.then orelse return flip(o.ties(a, b), o.reverse);
        return flip(o.keyOrder(then, a, b).differ() orelse o.ties(a, b), o.then_reverse);
    }

    fn flip(ord: std.math.Order, reverse: bool) std.math.Order {
        return if (reverse) ord.invert() else ord;
    }

    /// Ties: the most recently touched first.
    fn ties(o: Order, a: u32, b: u32) std.math.Order {
        const x = o.snap.proj.issues[a];
        const y = o.snap.proj.issues[b];
        return std.math.order(y.updated, x.updated).differ() orelse std.mem.order(u8, x.id, y.id);
    }

    /// Negative: `a` comes first, in the key's natural order. Times by
    /// local day when there is a `then` to order the day's issues.
    fn keyOrder(o: Order, key: SortKey, a: u32, b: u32) std.math.Order {
        const x = o.snap.proj.issues[a];
        const y = o.snap.proj.issues[b];
        return switch (key) {
            .updated => o.timeOrder(y.updated, x.updated),
            .created => o.timeOrder(y.created, x.created),
            .priority => std.math.order(rank(y), rank(x)),
            .title => titleOrder(x.title, y.title),
            .state => o.doneOrder(a, b).differ() orelse o.workflowOrder(a, b).differ() orelse
                std.mem.order(u8, x.state.text(), y.state.text()),
            .due => dateOrder(x.due_date, y.due_date),
            .start => dateOrder(x.start_date orelse x.due_date, y.start_date orelse y.due_date),
            .id => std.mem.order(u8, x.id, y.id),
            // Equal keys go by ID (format.md §3), whatever else differs.
            .rank => order_mod.compare(.of(x), .of(y)),
        };
    }

    fn doneOrder(o: Order, a: u32, b: u32) std.math.Order {
        const proj = o.snap.proj;
        return std.math.order(@intFromBool(proj.isDone(a)), @intFromBool(proj.isDone(b)));
    }

    fn timeOrder(o: Order, a: i64, b: i64) std.math.Order {
        if (o.then == null) return std.math.order(a, b);
        const da = fields_fmt.Date.fromUnixLocal(a, o.utc_offset_s);
        const db = fields_fmt.Date.fromUnixLocal(b, o.utc_offset_s);
        return da.order(db);
    }

    fn lessThan(o: Order, a: u32, b: u32) bool {
        return o.compare(a, b) == .lt;
    }

    /// In the configured order; states that aren't configured after, by
    /// name, and no workflow state last.
    fn workflowOrder(o: Order, a: u32, b: u32) std.math.Order {
        const wa = o.snap.proj.workflow(a);
        const wb = o.snap.proj.workflow(b);
        if (wa == null or wb == null) return std.math.order(
            @intFromBool(wa == null),
            @intFromBool(wb == null),
        );
        const states = o.snap.proj.options.workflow;
        const pa = position(states, wa.?);
        const pb = position(states, wb.?);
        return std.math.order(pa, pb).differ() orelse std.mem.order(u8, wa.?, wb.?);
    }

    fn position(states: []const []const u8, w: []const u8) usize {
        for (states, 0..) |st, n| if (std.mem.eql(u8, st, w)) return n;
        return states.len;
    }

    fn rank(i: Issue) u8 {
        return if (i.priority) |p| p.rank() else 0;
    }

    fn titleOrder(a: []const u8, b: []const u8) std.math.Order {
        const n = @min(a.len, b.len);
        for (a[0..n], b[0..n]) |x, y| {
            const o = std.math.order(std.ascii.toLower(x), std.ascii.toLower(y));
            if (o != .eq) return o;
        }
        return std.math.order(a.len, b.len);
    }

    /// Earliest first; without a date last.
    fn dateOrder(a: ?fields_fmt.Date, b: ?fields_fmt.Date) std.math.Order {
        if (a != null and b != null) return a.?.order(b.?);
        if (a == null and b == null) return .eq;
        return if (a != null) .lt else .gt;
    }
};

fn sort(snap: Source, items: []u32, q: Query) void {
    stableSort(
        u32,
        items,
        Order.of(snap, q),
        Order.lessThan,
    );
}

/// The list's rows.
pub fn rows(arena: Allocator, snap: Source, q: Query) Allocator.Error![]const Row {
    var buf: [max_terms]Term = undefined;
    const terms = parseTerms(q.text, &buf);
    const n: u32 = @intCast(snap.proj.issues.len);
    var out: std.ArrayList(Row) = .empty;
    if (!q.tree) {
        var hits: std.ArrayList(u32) = .empty;
        for (0..n) |i| if (shown(snap, @intCast(i), q, terms)) try hits.append(arena, @intCast(i));
        sort(snap, hits.items, q);
        try out.ensureTotalCapacity(arena, hits.items.len);
        for (hits.items) |i| out.appendAssumeCapacity(
            .{ .issue = i, .inherited = q.milestone != null and inherits(snap, i) },
        );
        return out.items;
    }

    // Matches and their ancestors.
    const keep = try arena.alloc(enum { no, context, hit }, n);
    @memset(keep, .no);
    for (0..n) |idx| {
        const i: u32 = @intCast(idx);
        if (!shown(snap, i, q, terms)) continue;
        keep[i] = .hit;
        var p = snap.proj.parent[i];
        var guard: u32 = 0;
        while (p != none and guard < n) : (guard += 1) {
            if (keep[p] == .no) keep[p] = .context;
            p = snap.proj.parent[p];
        }
    }

    // Depth first, siblings in order, without recursion.
    const Frame = struct { issue: u32, depth: u8 };
    var stack: std.ArrayList(Frame) = .empty;
    var level: std.ArrayList(u32) = .empty;
    for (snap.proj.roots) |r| if (keep[r] != .no) try level.append(arena, r);
    sort(snap, level.items, q);
    var k = level.items.len;
    while (k > 0) {
        k -= 1;
        try stack.append(arena, .{ .issue = level.items[k], .depth = 0 });
    }
    while (stack.pop()) |f| {
        assert(keep[f.issue] != .no);
        try out.append(arena, .{
            .issue = f.issue,
            .depth = f.depth,
            .context = keep[f.issue] == .context,
            // A context row isn't in the milestone, by inheriting or not.
            .inherited = q.milestone != null and keep[f.issue] == .hit and inherits(snap, f.issue),
        });
        level.clearRetainingCapacity();
        for (snap.proj.children[f.issue]) |c| if (keep[c] != .no) try level.append(arena, c);
        sort(snap, level.items, q);
        k = level.items.len;
        while (k > 0) {
            k -= 1;
            try stack.append(
                arena,
                .{ .issue = level.items[k], .depth = @min(f.depth + 1, max_depth) },
            );
        }
    }
    assert(out.items.len <= n);
    return out.items;
}

pub const Column = struct {
    /// A workflow state, or "done".
    name: []const u8,
    done: bool,
    cards: []const u32,
    /// Cards can move here: done, a configured workflow state, or none.
    /// Not a state only some issues have.
    target: bool = true,
};

/// The board's columns: the workflow states in order, states issues have
/// that aren't configured, and done work last.
pub fn board(arena: Allocator, snap: Source, q: Query) Allocator.Error![]const Column {
    var buf: [max_terms]Term = undefined;
    const terms = parseTerms(q.text, &buf);
    var names: std.ArrayList([]const u8) = .empty;
    try names.appendSlice(arena, snap.proj.options.workflow);
    var cards: std.ArrayList(std.ArrayList(u32)) = .empty;
    for (names.items) |_| try cards.append(arena, .empty);
    var done: std.ArrayList(u32) = .empty;

    for (0..snap.proj.issues.len) |idx| {
        const i: u32 = @intCast(idx);
        if (!shown(snap, i, q, terms)) continue;
        if (snap.proj.isDone(i)) {
            try done.append(arena, i);
            continue;
        }
        const w = snap.proj.workflow(i) orelse "";
        const col = for (names.items, 0..) |name, c| {
            if (std.mem.eql(u8, name, w)) break c;
        } else blk: {
            try names.append(arena, w);
            try cards.append(arena, .empty);
            break :blk names.items.len - 1;
        };
        try cards.items[col].append(arena, i);
    }

    const configured = snap.proj.options.workflow.len;
    const out = try arena.alloc(Column, names.items.len + 1);
    for (names.items, cards.items, out[0..names.items.len], 0..) |name, *c, *col, n| {
        sort(snap, c.items, q);
        col.* = .{
            .name = if (name.len == 0) "(none)" else name,
            .done = false,
            .cards = c.items,
            .target = n < configured or name.len == 0,
        };
    }
    sort(snap, done.items, q);
    out[names.items.len] = .{ .name = "done", .done = true, .cards = done.items };
    return out;
}

const testing = std.testing;

test parseTerms {
    var buf: [max_terms]Term = undefined;
    const t = parseTerms("login -label:ui @ada is:blocked p:", &buf);
    try testing.expectEqual(@as(usize, 5), t.len);
    try testing.expectEqual(Term.Key.word, t[0].key);
    try testing.expect(t[1].negate);
    try testing.expectEqual(Term.Key.label, t[1].key);
    try testing.expectEqualStrings("ui", t[1].value);
    try testing.expectEqual(Term.Key.assignee, t[2].key);
    try testing.expectEqualStrings("ada", t[2].value);
    try testing.expectEqual(Term.Key.is, t[3].key);
    try testing.expectEqualStrings("", t[4].value);
    try testing.expect(asksRemote("login -is:Unpushed"));
    try testing.expect(!asksRemote("unpushed is:blocked"));
}

test problem {
    var buf: [problem_max]u8 = undefined;
    const fine = "login fix:it label:ui -is:Blocked @ada p:HIGH p: s:whatever w:x is:closed";
    try testing.expect(problem(&buf, fine) == null);
    try testing.expectEqualStrings(
        "unknown is:overdue, try blocked, child, root, parent, unassigned, conflict, problem, " ++
            "unpushed, quarantined, open, done, closed",
        problem(&buf, "label:ui is:overdue").?,
    );
    try testing.expectEqualStrings(
        "unknown priority:hgih, try low, medium, high, critical",
        problem(&buf, "-p:hgih").?,
    );
    const long = "is:".* ++ @as([300]u8, @splat('x'));
    try testing.expectEqualStrings("unknown filter term", problem(&buf, &long).?);
    var many: [2 * (max_terms + 1)]u8 = undefined;
    for (&many, 0..) |*c, n| c.* = if (n % 2 == 0) 'x' else ' ';
    try testing.expectEqualStrings("only the first 32 filter terms count", problem(&buf, &many).?);
}

test typos {
    try testing.expectEqual(@as(?usize, 0), typos("Label", "label"));
    try testing.expectEqual(@as(?usize, 1), typos("labl", "label"));
    try testing.expectEqual(@as(?usize, 1), typos("bgu", "bug"));
    try testing.expectEqual(@as(?usize, 2), typos("status", "state"));
    try testing.expectEqual(@as(?usize, 3), typos("", "bug"));
    const long: [65]u8 = @splat('x');
    try testing.expectEqual(@as(?usize, null), typos(&long, "x"));
}
