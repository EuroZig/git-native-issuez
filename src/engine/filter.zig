//! Which issues a list, a board or a timeline shows, and in what order:
//! what the TUI and a view of `.gitissuez` filter and sort by.
//!
//! The filter text is words and `key:value` terms, all of which must
//! match; a leading `-` negates a term, and a value with blanks goes in
//! double quotes, `\"` and `\\` in them a quote and a backslash:
//!
//!     login bug label:ui -label:wontfix @ada p:high milestone:"v1.0 Launch"
//!
//! A quote opens only where a value starts (the term's, after `-`, `@`,
//! `key:` or `milestone:=`); elsewhere it is a character like any other.
//! Text after the closing quote is no part of the value, and `problem`
//! says so.
//!
//! Plain words match the title (ignoring ASCII case), an ID prefix or a
//! label. Keys: `label:`/`l:`, `assignee:`/`a:`/`@`, `priority:`/`p:`,
//! `state:`/`s:`, `workflow:`/`w:`, `milestone:`/`m:` (part of the name;
//! `milestone:=` the whole name), `parent:` (ID prefix), `review:` (part
//! of the email of someone whose review a patch waits for), and `is:` with
//! `blocked`, `child`, `root`, `parent`, `unassigned`, `conflict`,
//! `problem`, `unpushed`, `quarantined`, `patch`, `draft`, `merged`, `open`
//! and `done` (or `closed`).
//! Patches are left out unless a term asks for them: `review:`, `is:patch`,
//! `is:draft` or `is:merged`.
//! A term with a value it doesn't know is false, and `problem` says so.
//! `complete` offers what may come in place of the term at the cursor,
//! the values issues have.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const stableSort = @import("../sort.zig").stable;
const fields_fmt = @import("../format/fields.zig");
const order_mod = @import("order.zig");
const Priority = @import("../format/core.zig").Priority;
const Issue = @import("../model/issue.zig").Issue;
const patch_model = @import("../model/patch.zig");
const Oid = @import("../backend/object.zig").Oid;
const Signature = @import("../backend/object.zig").Signature;
const Projection = @import("projection.zig").Projection;
const Id = @import("store.zig").Id;
const fuzzy = @import("fuzzy.zig");
const shortId = @import("../format/uuid.zig").shortId;

/// What a filter reads: the projection over the issues (`Catalog.project`,
/// `store.Snapshot`), and what a remote doesn't have.
pub const Source = struct {
    proj: *const Projection,
    /// By issue ID, for `is:unpushed` and `is:quarantined`
    /// (`Sync.heldBack`); null: they match nothing.
    unpushed: ?*const std.StringHashMapUnmanaged(bool) = null,
    quarantined: ?*const std.StringHashMapUnmanaged(void) = null,
    /// Only patches, whatever the filter asks for.
    patches: bool = false,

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
    if (!isListed(snap, i, asksPatches(terms))) return false;
    if (q.milestone) |m| if (!m.holdsIn(q.effective orelse snap.proj.milestone, i)) return false;
    return matches(snap, i, q.scope, terms);
}

/// Whether issue `i` is of the kind that is listed: issues, or patches
/// when the terms ask for them.
fn isListed(snap: Source, i: u32, asked: bool) bool {
    return (snap.proj.issues[i].kind == .patch) == (snap.patches or asked);
}

/// Whether a term only patches meet is among them.
fn asksPatches(terms: []const Term) bool {
    for (terms) |t| if (!t.negate) switch (t.key) {
        .review => return true,
        .is => switch (known(Is, t.value) orelse continue) {
            .patch, .draft, .merged => return true,
            else => {},
        },
        else => {},
    };
    return false;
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
    /// `milestone:=`: the whole name, not part of it.
    exact: bool = false,

    const Key = enum {
        word,
        label,
        assignee,
        priority,
        state,
        workflow,
        milestone,
        parent,
        review,
        is,
    };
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
    patch,
    draft,
    merged,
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
    var p: Parsed = .{};
    const terms = parseTerms(text, &p);
    if (p.values.problem(buf)) |m| return m;
    for (terms) |t| {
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
    var it: Tokens = .{ .text = text };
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

/// The terms and their values: room for `parseTerms`.
const Parsed = struct {
    terms: [max_terms]Term = undefined,
    values: Values = .{},
};

fn parseTerms(text: []const u8, p: *Parsed) []const Term {
    var n: usize = 0;
    var it: Tokens = .{ .text = text };
    while (it.next()) |raw| {
        if (n == max_terms) break;
        var tok = raw;
        const negate = tok.len > 1 and tok[0] == '-';
        if (negate) tok = tok[1..];
        var term: Term = .{ .negate = negate, .key = .word, .value = tok };
        var value = tok;
        if (tok.len > 1 and tok[0] == '@') {
            term.key = .assignee;
            value = tok[1..];
        } else if (std.mem.findScalar(u8, tok, ':')) |colon| {
            if (keyOf(tok[0..colon])) |k| {
                term.key = k;
                value = tok[colon + 1 ..];
                if (k == .milestone and value.len > 0 and value[0] == '=') {
                    term.exact = true;
                    value = value[1..];
                }
            }
        }
        term.value = p.values.of(value);
        p.terms[n] = term;
        n += 1;
    }
    return p.terms[0..n];
}

/// Internal: a filter's terms as written: split at blanks, but not in
/// double quotes, so a value has blanks in them (`milestone:"v1.0
/// Launch"`). A quote opens where a value starts: the term's start, after
/// a leading `-` and `@`, after its first colon and an `=` there. An
/// unclosed quote runs to the end.
pub const Tokens = struct {
    text: []const u8,
    at: usize = 0,

    pub fn next(t: *Tokens) ?[]const u8 {
        const r = t.nextRange() orelse return null;
        return t.text[r.start..r.end];
    }

    pub fn nextRange(t: *Tokens) ?Range {
        const text = t.text;
        while (t.at < text.len and blank(text[t.at])) t.at += 1;
        if (t.at >= text.len) return null;
        const start = t.at;
        var opens = start;
        if (opens < text.len and text[opens] == '-') opens += 1;
        if (opens < text.len and text[opens] == '@') opens += 1;
        var colon = false;
        while (t.at < text.len and !blank(text[t.at])) {
            const c = text[t.at];
            if (c == '"' and t.at == opens) {
                t.at = if (closingQuote(text, t.at)) |close| close + 1 else text.len;
                continue;
            }
            if (c == ':' and !colon) {
                colon = true;
                opens = t.at + 1;
                if (opens < text.len and text[opens] == '=') opens += 1;
            }
            t.at += 1;
        }
        return .{ .start = start, .end = t.at };
    }
};

fn blank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// The quote that closes the one at `open`; null when none does.
fn closingQuote(text: []const u8, open: usize) ?usize {
    var i = open + 1;
    while (i < text.len) : (i += 1) switch (text[i]) {
        '\\' => if (i + 1 < text.len and escapes(text[i + 1])) {
            i += 1;
        },
        '"' => return i,
        else => {},
    };
    return null;
}

/// What a backslash in quotes escapes.
fn escapes(c: u8) bool {
    return c == '"' or c == '\\';
}

/// Internal: a value as written, without the double quotes it starts with.
pub const Unquoted = struct {
    /// Between the quotes, its escapes as written; an unclosed quote's
    /// to the end.
    inner: []const u8,
    /// It starts with a quote: a backslash in it may escape.
    quoted: bool = false,
    /// After the closing quote: no part of the value.
    after: []const u8 = "",

    /// `inner` with its escapes resolved, into `buf` of `inner.len`.
    pub fn resolve(u: Unquoted, buf: []u8) []const u8 {
        assert(buf.len >= u.inner.len);
        if (!u.quoted) return u.inner;
        var n: usize = 0;
        var i: usize = 0;
        while (i < u.inner.len) : (i += 1) {
            if (u.inner[i] == '\\' and i + 1 < u.inner.len and escapes(u.inner[i + 1])) i += 1;
            buf[n] = u.inner[i];
            n += 1;
        }
        return buf[0..n];
    }
};

/// Internal: `v` without its quotes, as `Tokens` reads them.
pub fn unquote(v: []const u8) Unquoted {
    if (v.len == 0 or v[0] != '"') return .{ .inner = v };
    const close = closingQuote(v, 0);
    return .{
        .inner = v[1 .. close orelse v.len],
        .quoted = true,
        .after = if (close) |c| v[c + 1 ..] else "",
    };
}

/// Internal: a filter's values as `parseTerms` reads them: unquoted, the
/// ones with a backslash resolved into `bytes`.
pub const Values = struct {
    bytes: [max_escaped]u8 = undefined,
    used: usize = 0,
    /// The first value with text after its closing quote, as written.
    stray: ?[]const u8 = null,
    /// Values with a backslash over `max_escaped` bytes in all: the rest
    /// stay as written.
    full: bool = false,

    pub fn of(vs: *Values, v: []const u8) []const u8 {
        const u = unquote(v);
        if (u.after.len > 0 and vs.stray == null) vs.stray = v;
        if (!u.quoted or std.mem.findScalar(u8, u.inner, '\\') == null) return u.inner;
        const room = vs.bytes[vs.used..];
        if (room.len < u.inner.len) {
            vs.full = true;
            return u.inner;
        }
        const out = u.resolve(room);
        vs.used += out.len;
        return out;
    }

    /// What is wrong with them, into `buf`; null when nothing is.
    pub fn problem(vs: *const Values, buf: []u8) ?[]const u8 {
        if (vs.stray) |v| return std.fmt.bufPrint(
            buf,
            "{s}: text after the closing quote is no part of the value",
            .{v},
        ) catch "text after a closing quote is no part of the value";
        if (vs.full) return std.fmt.comptimePrint(
            "quoted values with a backslash over {d} bytes match as written",
            .{max_escaped},
        );
        return null;
    }
};

pub const max_escaped = 1024;

const key_names = [_]struct { []const u8, Term.Key }{
    .{ "label", .label },         .{ "l", .label },
    .{ "assignee", .assignee },   .{ "a", .assignee },
    .{ "priority", .priority },   .{ "p", .priority },
    .{ "state", .state },         .{ "s", .state },
    .{ "workflow", .workflow },   .{ "w", .workflow },
    .{ "milestone", .milestone }, .{ "m", .milestone },
    .{ "parent", .parent },       .{ "review", .review },
    .{ "is", .is },
};

/// The key a term's text before its colon names, in any case.
fn keyOf(name: []const u8) ?Term.Key {
    for (key_names) |entry| if (std.ascii.eqlIgnoreCase(name, entry[0])) return entry[1];
    return null;
}

/// Whether the filter text asks what a remote has (`is:unpushed`,
/// `is:quarantined`), so needs a `Source` that knows.
pub fn asksRemote(text: []const u8) bool {
    var p: Parsed = .{};
    for (parseTerms(text, &p)) |t| {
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
    var p: Parsed = .{};
    for (parseTerms(text, &p)) |t| {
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
        const op = if (t.exact) "=" else "";
        const near = nearestValue(snap.proj, t) orelse return std.fmt.bufPrint(
            buf,
            "no issue has {t}:{s}{f}",
            .{ t.key, op, quoted(t.value) },
        ) catch "no issue has a term of the filter";
        return std.fmt.bufPrint(
            buf,
            "no issue has {t}:{s}{f}, did you mean {t}:{s}{f}?",
            .{ t.key, op, quoted(t.value), t.key, op, quoted(near) },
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
            if (milestoneMatches(m.name, t)) return true;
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
        .milestone => milestoneMatches(snap.proj.milestoneName(i) orelse "", t),
        .parent => snap.proj.parent[i] != none and
            std.mem.startsWith(u8, snap.proj.issues[snap.proj.parent[i]].id, v),
        .review => reviewAwaited(issue, v),
        .is => isMatches(snap, i, v),
    };
}

/// Whether an open patch waits for the review of someone with `who` in
/// their email; empty: of nobody.
fn reviewAwaited(issue: Issue, who: []const u8) bool {
    const p = &(issue.patch orelse return false);
    for (p.reviewers) |a| {
        if (!p.awaitsReviewOf(a.email)) continue;
        if (who.len == 0) return false;
        if (containsIgnoreCase(a.email, who)) return true;
    }
    return who.len == 0;
}

/// The milestone of that name: empty for none.
fn milestoneMatches(name: []const u8, t: Term) bool {
    if (t.value.len == 0) return name.len == 0;
    if (t.exact) return std.ascii.eqlIgnoreCase(name, t.value);
    return containsIgnoreCase(name, t.value);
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
        .patch => issue.kind == .patch,
        .draft => patch_model.statusOf(&issue, proj.options.done_states) == .draft,
        .merged => patch_model.isMerged(&issue),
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

pub const Counts = struct { open: u32 = 0, done: u32 = 0 };

/// How many issues the query's text and milestone match, open and done,
/// whatever its scope: what a view's filter holds, shown or not.
pub fn counts(snap: Source, q: Query) Counts {
    var parsed: Parsed = .{};
    const terms = parseTerms(q.text, &parsed);
    var all = q;
    all.scope = .all;
    var c: Counts = .{};
    for (0..snap.proj.issues.len) |idx| {
        const i: u32 = @intCast(idx);
        if (!shown(snap, i, all, terms)) continue;
        if (snap.proj.isDone(i)) c.done += 1 else c.open += 1;
    }
    return c;
}

/// The list's rows.
pub fn rows(arena: Allocator, snap: Source, q: Query) Allocator.Error![]const Row {
    var parsed: Parsed = .{};
    const terms = parseTerms(q.text, &parsed);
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
    var parsed: Parsed = .{};
    const terms = parseTerms(q.text, &parsed);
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

// ─── Completion ────────────────────────────────────────────────────────

/// What may come in place of the term the cursor is in, best first.
pub const Completion = struct {
    /// The term's bytes in the text, what an item replaces: the cursor's
    /// term as `parseTerms` splits the text, empty between two blanks.
    start: usize = 0,
    end: usize = 0,
    items: []const Item = &.{},

    pub const Kind = enum {
        /// `label:`: a key, a value to follow.
        key,
        label,
        milestone,
        assignee,
        priority,
        state,
        workflow,
        is,
        parent,
        /// Whose review a patch waits for.
        review,
        /// The milestones view's `has:` and `no:`.
        field,
        /// The milestones view's `due:`.
        due,
    };

    pub const Item = struct {
        /// In place of the term: a whole term (`label:bug`, `-@ada`), or a
        /// key (`label:`) for its value to follow.
        text: []const u8,
        /// What a list shows: the value (`bug`), the key (`label:`); for
        /// a parent, its ID and title.
        display: []const u8,
        kind: Kind,
        /// How many issues have it, a milestone's status; "" for none.
        detail: []const u8,
        score: i32,
        /// Byte offsets into `display` of the typed characters.
        positions: []const u16,

        /// A whole term: a space goes after it.
        pub fn whole(it: Item) bool {
            return it.kind != .key;
        }
    };
};

/// Internal: the cursor's term in the text, as `parseTerms` splits it:
/// from the blank before it to the one after.
pub fn termAt(text: []const u8, cursor: usize) Range {
    const at = @min(cursor, text.len);
    var it: Tokens = .{ .text = text };
    // The terms as the parser splits them, quotes kept together.
    while (it.nextRange()) |r| {
        if (r.start > at) break;
        if (at <= r.end) return r;
    }
    return .{ .start = at, .end = at };
}

/// Internal: what a completion offers, collected, then ranked by `finish`.
pub const Offers = struct {
    arena: Allocator,
    cands: std.ArrayList(fuzzy.Candidate) = .empty,
    infos: std.ArrayList(Info) = .empty,

    pub const Info = struct {
        kind: Completion.Kind,
        /// The term, without a `-`.
        text: []const u8,
        note: []const u8 = "",
        /// Shown after the note: `3 issues`.
        count: ?u32 = null,
        unit: []const u8 = "issue",
        /// Other values the term matches too (`milestone:v1` also
        /// `v1.0`): said in the detail.
        also: u32 = 0,
    };

    /// Over `fuzzy.max_candidates`, it is left out.
    pub fn add(o: *Offers, display: []const u8, weight: u32, info: Info) Allocator.Error!void {
        if (o.cands.items.len >= fuzzy.max_candidates) return;
        try o.cands.append(o.arena, .{ .text = display, .weight = weight });
        try o.infos.append(o.arena, info);
    }

    /// The best `limit` of them for `query`, negated with `negate`; not
    /// the term as it is, nor as `same` writes it (`p:high` as
    /// `priority:high`).
    pub fn finish(
        o: *Offers,
        range: Range,
        term: []const u8,
        same: []const u8,
        negate: bool,
        query: []const u8,
        limit: usize,
    ) Allocator.Error!Completion {
        const a = o.arena;
        const ranked = try fuzzy.rank(a, query, o.cands.items, fuzzy.max_candidates);
        var items: std.ArrayList(Completion.Item) = .empty;
        for (ranked) |r| {
            if (items.items.len >= limit) break;
            const info = o.infos.items[r.index];
            const text = if (negate) try std.mem.concat(a, u8, &.{ "-", info.text }) else info.text;
            const plain = if (negate) text[1..] else text;
            const eq = std.ascii.eqlIgnoreCase;
            if (eq(text, term) or eq(plain, same)) continue;
            const counted = if (info.count) |n| try std.fmt.allocPrint(a, "{s}{s}{d} {s}{s}", .{
                info.note,
                if (info.note.len > 0) ", " else "",
                n,
                info.unit,
                if (n == 1) "" else "s",
            }) else info.note;
            const detail = if (info.also > 0) try std.fmt.allocPrint(a, "{s}{s}+{d} more", .{
                counted,
                if (counted.len > 0) ", " else "",
                info.also,
            }) else counted;
            try items.append(a, .{
                .text = text,
                .display = o.cands.items[r.index].text,
                .kind = info.kind,
                .detail = detail,
                .score = r.match.score,
                .positions = try a.dupe(u16, r.match.positions()),
            });
        }
        return .{ .start = range.start, .end = range.end, .items = items.items };
    }
};

/// Internal: names counted in the order first seen, at most
/// `fuzzy.max_candidates` of them.
pub const Tally = struct {
    map: std.StringArrayHashMapUnmanaged(Entry) = .empty,

    pub const Entry = struct {
        /// As first seen: the filter matches it in any case, so `Bug`
        /// and `bug` are one.
        name: []const u8,
        count: u32 = 0,
        status: ?fields_fmt.MilestoneStatus = null,
    };

    /// Null when there are too many already.
    pub fn add(t: *Tally, a: Allocator, name: []const u8, n: u32) Allocator.Error!?*Entry {
        var buf: [fuzzy.max_candidate]u8 = undefined;
        const folded = if (name.len <= buf.len) std.ascii.lowerString(&buf, name) else name;
        if (t.map.getPtr(folded)) |e| {
            e.count += n;
            return e;
        }
        if (t.map.count() >= fuzzy.max_candidates) return null;
        try t.map.put(a, try a.dupe(u8, folded), .{ .name = name, .count = n });
        return t.map.getPtr(folded);
    }

    /// The names, as first seen.
    pub fn names(t: *const Tally, a: Allocator) Allocator.Error![]const []const u8 {
        const out = try a.alloc([]const u8, t.map.count());
        for (out, t.map.values()) |*o, e| o.* = e.name;
        return out;
    }
};

/// Internal: how a value is typed after `prefix` (`milestone:`): as it
/// is, in double quotes when it has a blank or starts with a quote or `=`
/// (`milestone:"v1.0 Launch"`, `quoted`). `part`: the key matches part of
/// a name (`milestone:`, a word); `also` says how many of `others` the
/// term matches too (`milestone:v1` also `v1.0`).
pub fn writable(
    a: Allocator,
    prefix: []const u8,
    value: []const u8,
    part: bool,
    others: []const []const u8,
) Allocator.Error!Typed {
    return .{
        .text = try std.fmt.allocPrint(a, "{s}{f}", .{
            prefix,
            Quoted{ .value = value, .word = prefix.len == 0 },
        }),
        .also = if (part) alsoMatched(value, &.{value}, others) else 0,
    };
}

/// `value` after a key as a term writes it (`writable`), for `{f}`.
fn quoted(value: []const u8) Quoted {
    return .{ .value = value };
}

/// Internal: a value as a term writes it, for `{f}`.
pub const Quoted = struct {
    value: []const u8,
    /// No key before it: quoted also where it would read as one, or as a
    /// `-` or an `@`.
    word: bool = false,

    fn needed(q: Quoted) bool {
        const v = q.value;
        if (v.len == 0) return false;
        if (std.mem.findAny(u8, v, " \t") != null) return true;
        if (v[0] == '"' or v[0] == '=') return true;
        if (!q.word) return false;
        return v[0] == '-' or v[0] == '@' or std.mem.findScalar(u8, v, ':') != null;
    }

    pub fn format(q: Quoted, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!q.needed()) return w.writeAll(q.value);
        try w.writeByte('"');
        for (q.value) |c| {
            if (escapes(c)) try w.writeByte('\\');
            try w.writeByte(c);
        }
        try w.writeByte('"');
    }
};

pub const Typed = struct { text: []const u8, also: u32 = 0 };

/// The others than `value` that have every one of `pieces`.
fn alsoMatched(value: []const u8, pieces: []const []const u8, others: []const []const u8) u32 {
    var n: u32 = 0;
    for (others) |o| {
        if (std.ascii.eqlIgnoreCase(o, value)) continue;
        const all = for (pieces) |p| {
            if (!containsIgnoreCase(o, p)) break false;
        } else true;
        n += @intFromBool(all);
    }
    return n;
}

const max_parent_title = 120;

/// What may come in place of the term at `cursor` in the filter `text`:
/// at most `limit` items, from at most `fuzzy.max_candidates` candidates.
/// A term without a key yet offers the keys and, once something is typed,
/// the labels and milestones as whole terms (`label:bug`); `key:value`
/// (`l:` and `@` too) the key's values, all of them by how many issues
/// have each while the value is empty. Milestones: the catalog's open
/// ones, then completed ones, then the names issues have as text;
/// retired ones only as issues have them. A value with a blank goes in
/// quoted (`writable`). A leading `-` stays. The term as typed is no item.
pub fn complete(
    arena: Allocator,
    snap: Source,
    text: []const u8,
    cursor: usize,
    limit: usize,
) Allocator.Error!Completion {
    const range = termAt(text, cursor);
    const term = text[range.start..range.end];
    var tok = term;
    const negate = tok.len > 0 and tok[0] == '-';
    if (negate) tok = tok[1..];
    var key: ?Term.Key = null;
    var value = tok;
    if (tok.len > 0 and tok[0] == '@') {
        key = .assignee;
        value = tok[1..];
    } else if (std.mem.findScalar(u8, tok, ':')) |colon| if (keyOf(tok[0..colon])) |k| {
        key = k;
        value = tok[colon + 1 ..];
    };
    // `milestone:=` stays: the whole name.
    const exact = key == .milestone and value.len > 0 and value[0] == '=';
    if (exact) value = value[1..];
    var o: Offers = .{ .arena = arena };
    var same = tok;
    var parsed: Parsed = .{};
    const asked = asksPatches(parseTerms(text, &parsed));
    if (key) |k| {
        try offerValues(&o, snap, k, exact, asked);
        same = try std.mem.concat(arena, u8, &.{ prefixOf(k), if (exact) "=" else "", value });
    } else {
        try offerKeys(&o);
        if (value.len > 0) {
            try offerValues(&o, snap, .label, false, asked);
            try offerValues(&o, snap, .milestone, false, asked);
        }
    }
    const u = unquote(value);
    const query = u.resolve(try arena.alloc(u8, u.inner.len));
    return o.finish(range, term, same, negate, query, limit);
}

/// What a whole term of `key` starts with.
fn prefixOf(key: Term.Key) []const u8 {
    return switch (key) {
        .label => "label:",
        .milestone => "milestone:",
        .assignee => "@",
        .priority => "priority:",
        .state => "state:",
        .workflow => "workflow:",
        .is => "is:",
        .parent => "parent:",
        .review => "review:",
        .word => unreachable,
    };
}

fn offerKeys(o: *Offers) Allocator.Error!void {
    const keys = [_]struct { []const u8, []const u8 }{
        .{ "label:", "or l:" },
        .{ "milestone:", "or m:" },
        .{ "assignee:", "or a:, @" },
        .{ "priority:", "or p:" },
        .{ "state:", "or s:" },
        .{ "workflow:", "or w:" },
        .{ "is:", "" },
        .{ "parent:", "" },
        .{ "review:", "patches" },
    };
    for (keys, 0..) |k, n| try o.add(k[0], @intCast(keys.len - n), .{
        .kind = .key,
        .text = k[0],
        .note = k[1],
    });
}

/// `key`'s values, as whole terms; `exact`: `milestone:=`. Counted over the
/// issues listed, `asked` with patches.
fn offerValues(
    o: *Offers,
    snap: Source,
    key: Term.Key,
    exact: bool,
    asked: bool,
) Allocator.Error!void {
    const a = o.arena;
    const proj = snap.proj;
    const print = std.fmt.allocPrint;
    var tally: Tally = .{};
    const prefix = if (exact) "milestone:=" else prefixOf(key);
    const kind: Completion.Kind = switch (key) {
        .word => unreachable,
        inline else => |k| @field(Completion.Kind, @tagName(k)),
    };
    switch (key) {
        .word => unreachable,
        .is => {
            for (std.enums.values(Is)) |is| {
                // `closed` is `done`'s other name: one of them offered.
                if (is == .closed) continue;
                var n: u32 = 0;
                const patches = asked or switch (is) {
                    .patch, .draft, .merged => true,
                    else => false,
                };
                for (proj.issues, 0..) |issue, i| {
                    if (issue.deleted or !isListed(snap, @intCast(i), patches)) continue;
                    if (isMatches(snap, @intCast(i), @tagName(is))) n += 1;
                }
                try o.add(@tagName(is), n, .{
                    .kind = .is,
                    .text = try print(a, "is:{t}", .{is}),
                    .count = n,
                });
            }
            return;
        },
        .priority => {
            var by_priority: [std.enums.values(Priority).len]u32 = @splat(0);
            for (proj.issues, 0..) |issue, i| {
                if (issue.deleted or !isListed(snap, @intCast(i), asked)) continue;
                const p = known(Priority, issue.field("Priority") orelse continue) orelse continue;
                by_priority[@backingInt(p)] += 1;
            }
            for (std.enums.values(Priority), by_priority) |p, n| try o.add(@tagName(p), n, .{
                .kind = .priority,
                .text = try print(a, "priority:{t}", .{p}),
                .count = n,
            });
            return;
        },
        .parent => {
            for (proj.issues, 0..) |issue, i| {
                if (issue.deleted or proj.children[i].len == 0) continue;
                var title = issue.title[0..@min(issue.title.len, max_parent_title)];
                while (title.len < issue.title.len and title.len > 0 and
                    issue.title[title.len] & 0xC0 == 0x80) title = title[0 .. title.len - 1];
                const short = shortId(issue.id);
                const n: u32 = @intCast(proj.children[i].len);
                try o.add(try print(a, "{s} {s}", .{ short, title }), n, .{
                    .kind = .parent,
                    .text = try std.mem.concat(a, u8, &.{ "parent:", short }),
                    .count = n,
                    .unit = "sub-issue",
                });
            }
            return;
        },
        .state => {
            for (base_states) |x| _ = try tally.add(a, x, 0);
            for (proj.options.done_states) |x| _ = try tally.add(a, x, 0);
            for (proj.issues, 0..) |issue, i| {
                if (issue.deleted or !isListed(snap, @intCast(i), asked)) continue;
                const state = issue.state.text();
                _ = try tally.add(a, state, 1);
                // `state:done` matches every done one; counted above if so named.
                if (proj.isDone(@intCast(i)) and !std.ascii.eqlIgnoreCase(state, "done"))
                    _ = try tally.add(a, "done", 1);
            }
        },
        .workflow => {
            for (proj.options.workflow) |w| _ = try tally.add(a, w, 0);
            for (proj.issues, 0..) |issue, i| {
                if (issue.deleted or !isListed(snap, @intCast(i), asked)) continue;
                _ = try tally.add(a, proj.workflow(@intCast(i)) orelse continue, 1);
            }
        },
        .label => for (proj.issues, 0..) |issue, i| {
            if (issue.deleted or !isListed(snap, @intCast(i), asked)) continue;
            for (issue.labels) |l| _ = try tally.add(a, l, 1);
        },
        .assignee => for (proj.issues, 0..) |issue, i| {
            if (issue.deleted or !isListed(snap, @intCast(i), asked)) continue;
            // `<uuid> <email>`: the email, which may have a blank.
            const field = issue.field("Assignee") orelse continue;
            const email = (fields_fmt.Assignee.parse(field) orelse continue).email;
            _ = try tally.add(a, email, 1);
        },
        .review => for (proj.issues) |issue| {
            if (issue.deleted) continue;
            const p = &(issue.patch orelse continue);
            for (p.reviewers) |r| {
                if (p.awaitsReviewOf(r.email)) _ = try tally.add(a, r.email, 1);
            }
        },
        .milestone => {
            for ([_]fields_fmt.MilestoneStatus{ .open, .completed, .retired }) |status| {
                for (proj.options.milestones orelse &.{}) |m| {
                    if (m.status != status or m.name.len == 0) continue;
                    const e = try tally.add(a, m.name, 0) orelse continue;
                    if (e.status == null) e.status = status;
                }
            }
            for (proj.issues, 0..) |issue, i| {
                if (issue.deleted or !isListed(snap, @intCast(i), asked)) continue;
                _ = try tally.add(a, proj.milestoneName(@intCast(i)) orelse continue, 1);
            }
        },
    }
    const names = try tally.names(a);
    for (names, tally.map.values()) |name, e| {
        if (e.status == .retired and e.count == 0) continue;
        const part = (key == .milestone and !exact) or key == .assignee or
            key == .review;
        const typed = try writable(a, prefix, name, part, names);
        const rank_of: u32 = if (e.status) |st| switch (st) {
            .open => 2,
            .completed => 1,
            .retired => 0,
        } else 0;
        try o.add(name, (rank_of << 24) | @min(e.count, (1 << 24) - 1), .{
            .kind = kind,
            .text = typed.text,
            .note = if (e.status) |st| @tagName(st) else "",
            .count = e.count,
            .also = typed.also,
        });
    }
}

const testing = std.testing;

test parseTerms {
    var p: Parsed = .{};
    const t = parseTerms("login -label:ui @ada is:blocked p:", &p);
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
            "unpushed, quarantined, patch, draft, merged, open, done, closed",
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

/// Four issues, one deleted, over four milestones, for `complete`.
const CompleteFixture = struct {
    arena_state: std.heap.ArenaAllocator,
    proj: Projection,

    fn init(fx: *CompleteFixture) !void {
        fx.arena_state = .init(testing.allocator);
        const a = fx.arena_state.allocator();
        const of = struct {
            fn f(id: []const u8, title: []const u8, labels: []const []const u8) Issue {
                return .{
                    .id = id,
                    .tip = undefined,
                    .root = undefined,
                    .roots = 1,
                    .title = title,
                    .title_override = null,
                    .description = "",
                    .state = .open,
                    .labels = labels,
                    .fields = &.{},
                    .conflicts = &.{},
                    .author = undefined,
                    .created = 1,
                    .updated = 1,
                    .comments = &.{},
                    .format_version = "1",
                    .commit_count = 1,
                    .log = &.{},
                };
            }
        }.f;
        const issues = try a.alloc(Issue, 4);
        issues[0] = of("aaaa1111", "Login page", &.{ "bug", "ui" });
        issues[0].fields = &.{
            .{ .key = "Assignee", .value = "ada@example.com" },
            .{ .key = "Priority", .value = "high" },
        };
        issues[0].setExtensions(.{ .milestone_id = "m1" });
        issues[1] = of("bbbb2222", "Rebuild docs", &.{ "rebuild", "needs review" });
        issues[1].setExtensions(.{ .parent = "aaaa1111" });
        // An email with a blank, as upstream takes one.
        issues[1].fields = &.{.{ .key = "Assignee", .value = "first last@x.y" }};
        issues[2] = of("cccc3333", "Crash", &.{"bug"});
        issues[2].state = .closed;
        issues[2].milestone = "2026 Q4";
        issues[3] = of("dddd4444", "Gone", &.{"ghost"});
        issues[3].deleted = true;
        fx.proj = try @import("projection.zig").build(a, issues, .{ .milestones = &.{
            .{ .id = "m1", .status = .open, .name = "v1.0" },
            .{ .id = "m2", .status = .completed, .name = "Q4 v1 later" },
            .{ .id = "m3", .status = .retired, .name = "old" },
            .{ .id = "m4", .status = .open, .name = "2026 Q3" },
        } });
    }

    fn deinit(fx: *CompleteFixture) void {
        fx.arena_state.deinit();
    }

    /// The items' texts, space-separated, with the cursor at the end.
    fn texts(fx: *CompleteFixture, text: []const u8) ![]const u8 {
        return fx.textsAt(text, text.len);
    }

    fn textsAt(fx: *CompleteFixture, text: []const u8, cursor: usize) ![]const u8 {
        const a = fx.arena_state.allocator();
        const c = try complete(a, .{ .proj = &fx.proj }, text, cursor, 8);
        var out: std.ArrayList(u8) = .empty;
        for (c.items, 0..) |it, n| {
            if (n > 0) try out.append(a, ' ');
            try out.appendSlice(a, it.text);
        }
        return out.items;
    }
};

test "complete: keys, and labels and milestones as whole terms" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectEqualStrings(
        "label: milestone: assignee: priority: state: workflow: is: parent:",
        try fx.texts(""),
    );
    try testing.expectEqualStrings("label:bug label:rebuild", try fx.texts("bu"));
    try testing.expectEqualStrings("milestone:", try fx.texts("mi"));
    try testing.expectEqualStrings("-label:bug -label:rebuild", try fx.texts("-bu"));
    const c = try complete(fx.arena_state.allocator(), .{ .proj = &fx.proj }, "bu", 2, 8);
    try testing.expectEqual(Completion.Kind.label, c.items[0].kind);
    try testing.expectEqualStrings("bug", c.items[0].display);
    try testing.expectEqualStrings("2 issues", c.items[0].detail);
    try testing.expectEqualSlices(u16, &.{ 0, 1 }, c.items[0].positions);
    try testing.expect(c.items[0].whole());
    const keys = try complete(fx.arena_state.allocator(), .{ .proj = &fx.proj }, "-", 1, 2);
    try testing.expectEqualStrings("-label:", keys.items[0].text);
    try testing.expect(!keys.items[0].whole());
    try testing.expectEqual(@as(usize, 2), keys.items.len);
}

test "complete: a key's values, short keys, negation" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    try testing.expectEqualStrings("label:bug label:rebuild", try fx.texts("l:bu"));
    try testing.expectEqualStrings("-label:bug -label:rebuild", try fx.texts("-LABEL:bu"));
    // By how many issues have each; not the deleted one's; one with a blank quoted.
    try testing.expectEqualStrings(
        "label:bug label:\"needs review\" label:rebuild label:ui",
        try fx.texts("l:"),
    );
    try testing.expectEqualStrings("label:\"needs review\"", try fx.texts("l:need"));
    // The whole email, quoted: not its last word.
    try testing.expectEqualStrings("@ada@example.com @\"first last@x.y\"", try fx.texts("@"));
    try testing.expectEqualStrings("@\"first last@x.y\"", try fx.texts("@las"));
    try testing.expectEqualStrings("@ada@example.com", try fx.texts("a:ad"));
    try testing.expectEqualStrings(
        "priority:high priority:critical priority:low priority:medium",
        try fx.texts("p:"),
    );
    try testing.expectEqualStrings("state:done", (try fx.texts("s:do"))[0..10]);
    try testing.expectEqualStrings(
        "workflow:ready workflow:review workflow:in-progress",
        try fx.texts("w:re"),
    );
    try testing.expectEqualStrings("is:blocked is:problem", try fx.texts("is:bl"));
    // A parent by its ID or its title, with how many sub-issues it has.
    try testing.expectEqualStrings("parent:aaaa111", try fx.texts("parent:"));
    const c = try complete(fx.arena_state.allocator(), .{ .proj = &fx.proj }, "parent:log", 10, 8);
    try testing.expectEqualStrings("aaaa111 Login page", c.items[0].display);
    try testing.expectEqualStrings("1 sub-issue", c.items[0].detail);
    try testing.expectEqual(Completion.Kind.parent, c.items[0].kind);
}

test "complete: an issue in a done state named `done` counts once" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    const issues = try a.dupe(Issue, fx.proj.issues);
    issues[1].state = .{ .other = "done" };
    fx.proj.issues = issues;
    fx.proj.options.done_states = &.{"done"};
    const c = try complete(a, .{ .proj = &fx.proj }, "s:don", 5, 8);
    try testing.expectEqualStrings("state:done", c.items[0].text);
    // It and the closed one.
    try testing.expectEqualStrings("2 issues", c.items[0].detail);
}

test "complete: milestones, open first; one with a blank in quotes" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    // Open (v1.0 with its sub-issue's), completed, as issues have them; no
    // retired one no issue is in. One with a blank whole, in quotes.
    try testing.expectEqualStrings(
        "milestone:v1.0 milestone:\"2026 Q3\" milestone:\"Q4 v1 later\" " ++
            "milestone:\"2026 Q4\"",
        try fx.texts("m:"),
    );
    try testing.expectEqualStrings(
        "-milestone:\"2026 Q3\" -milestone:\"2026 Q4\"",
        try fx.texts("-m:\"2026"),
    );
    try testing.expectEqualStrings(
        "milestone:v1.0 milestone:\"Q4 v1 later\"",
        try fx.texts("label:ui m:v1"),
    );
    const c = try complete(fx.arena_state.allocator(), .{ .proj = &fx.proj }, "m:v1", 4, 8);
    try testing.expectEqualStrings("open, 2 issues", c.items[0].detail);
    try testing.expectEqualStrings("Q4 v1 later", c.items[1].display);
    try testing.expectEqualStrings("completed, 0 issues", c.items[1].detail);
    // `milestone:=` keeps to whole names: nothing more matches.
    try testing.expectEqualStrings(
        "milestone:=v1.0 milestone:=\"Q4 v1 later\"",
        try fx.texts("m:=v1"),
    );
    try testing.expectEqualStrings("milestone:=\"2026 Q3\"", try fx.texts("m:=\"2026 Q3"));
    const e = try complete(fx.arena_state.allocator(), .{ .proj = &fx.proj }, "m:=v1", 5, 8);
    try testing.expectEqualStrings("open, 2 issues", e.items[0].detail);
}

test "rows: milestone:= is the whole name, milestone: part of it" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    const src: Source = .{ .proj = &fx.proj };
    const count = struct {
        fn of(arena: Allocator, s: Source, text: []const u8) !usize {
            return (try rows(arena, s, .{ .scope = .all, .text = text })).len;
        }
    }.of;
    // The sub-issue inherits v1.0.
    try testing.expectEqual(@as(usize, 2), try count(a, src, "m:v1"));
    try testing.expectEqual(@as(usize, 0), try count(a, src, "m:=v1"));
    try testing.expectEqual(@as(usize, 2), try count(a, src, "m:=V1.0"));
    try testing.expectEqual(@as(usize, 1), try count(a, src, "m:=\"2026 Q4\""));
    try testing.expectEqual(@as(usize, 0), try count(a, src, "m:=\"2026\""));
    try testing.expectEqual(@as(usize, 1), try count(a, src, "m:\"2026\""));
    try testing.expectEqual(@as(usize, 1), try count(a, src, "-m:=v1.0"));
}

test "rows: patches only where asked for" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    const issues = try a.dupe(Issue, fx.proj.issues);
    const ada: Signature = .{
        .name = "Ada",
        .email = "ada@x.y",
        .time = 1,
        .tz_offset_minutes = 0,
    };
    const head: Oid = try .parseHex(.sha1, &@as([40]u8, @splat('1')));
    issues[1].kind = .patch;
    issues[1].patch = .{
        .author = ada,
        .draft = true,
        .revisions = &.{.{ .head = head, .base = null, .recorded_in = head, .author = ada }},
        .current = 0,
        .reviewers = &.{.byEmail("bob@x.y")},
    };
    fx.proj.issues = issues;
    const src: Source = .{ .proj = &fx.proj };
    const ids = struct {
        fn of(arena: Allocator, s: Source, text: []const u8) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (try rows(arena, s, .{ .scope = .all, .key = .id, .text = text })) |r|
                try out.append(arena, s.proj.issues[r.issue].id[0]);
            return out.items;
        }
    }.of;
    try testing.expectEqualStrings("ac", try ids(a, src, ""));
    try testing.expectEqualStrings("ac", try ids(a, src, "-is:draft"));
    try testing.expectEqualStrings("b", try ids(a, src, "is:patch"));
    try testing.expectEqualStrings("b", try ids(a, src, "is:draft"));
    try testing.expectEqualStrings("b", try ids(a, src, "review:BOB"));
    for ([_][]const u8{ "review:ada", "review:", "is:merged", "is:patch label:bug" }) |none_has|
        try testing.expectEqualStrings("", try ids(a, src, none_has));
    try testing.expectEqual(@as(u32, 1), counts(src, .{}).open);
    try testing.expectEqualStrings("review:bob@x.y", try fx.texts("review:"));
    // Not among the labels, unless patches are asked for.
    try testing.expectEqualStrings("label:bug label:ui", try fx.texts("l:"));
    try testing.expectEqualStrings(
        "label:\"needs review\" label:rebuild",
        try fx.texts("is:patch l:"),
    );
    // A view of patches.
    const only: Source = .{ .proj = &fx.proj, .patches = true };
    try testing.expectEqualStrings("b", try ids(a, only, ""));
    try testing.expectEqualStrings("", try ids(a, only, "-is:draft"));
}

test "counts: open and done as the scopes' rows, whatever the query's scope" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    const src: Source = .{ .proj = &fx.proj };
    for ([_][]const u8{ "", "m:v1", "-m:=v1.0", "label:bug", "nothing-has-this" }) |text| {
        for ([_]Scope{ .open, .done, .all }) |scope| {
            const c = counts(src, .{ .scope = scope, .text = text });
            const open = try rows(a, src, .{ .scope = .open, .text = text });
            const done = try rows(a, src, .{ .scope = .done, .text = text });
            try testing.expectEqual(open.len, c.open);
            try testing.expectEqual(done.len, c.done);
        }
    }
    try testing.expect(counts(src, .{}).open + counts(src, .{}).done > 0);
}

test "complete: the cursor's term, in the middle; nothing to offer" {
    var fx: CompleteFixture = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena_state.allocator();
    const text = "p:high bu @ada";
    const c = try complete(a, .{ .proj = &fx.proj }, text, 8, 8);
    try testing.expectEqual(@as(usize, 7), c.start);
    try testing.expectEqual(@as(usize, 9), c.end);
    try testing.expectEqualStrings("label:bug", c.items[0].text);
    // At a term's start, that term; between two blanks, an empty one.
    try testing.expectEqualStrings("label:bug label:rebuild", try fx.textsAt(text, 7));
    const empty = try complete(a, .{ .proj = &fx.proj }, "p:high  bu", 7, 8);
    try testing.expectEqual(@as(usize, 7), empty.start);
    try testing.expectEqual(@as(usize, 7), empty.end);
    try testing.expectEqualStrings("label:", empty.items[0].text);
    // Nothing matches; the term as typed is no item.
    try testing.expectEqualStrings("", try fx.texts("zzz"));
    try testing.expectEqualStrings("", try fx.texts("label:bug"));
    try testing.expectEqualStrings("", try fx.texts("p:high"));
    const none_ = try complete(a, .{ .proj = &fx.proj }, "bu", 2, 0);
    try testing.expectEqual(@as(usize, 0), none_.items.len);
}

test writable {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const names = [_][]const u8{ "2026 Q3", "2026 Q4", "Q4 v1 later", "v1.0", "v1" };
    const m = "milestone:";
    // As it is; `v1` is in `v1.0` and `Q4 v1 later` too: said.
    const v1 = try writable(a, m, "v1", true, &names);
    try testing.expectEqualStrings("milestone:v1", v1.text);
    try testing.expectEqual(@as(u32, 2), v1.also);
    try testing.expectEqual(@as(u32, 0), (try writable(a, m, "v1.0", true, &names)).also);
    // With a blank: quoted, whole.
    const q4 = try writable(a, m, names[1], true, &names);
    try testing.expectEqualStrings("milestone:\"2026 Q4\"", q4.text);
    try testing.expectEqual(@as(u32, 0), q4.also);
    const label = try writable(a, "label:", "needs review", false, &names);
    try testing.expectEqualStrings("label:\"needs review\"", label.text);
    // Quotes and backslashes in quotes escaped; without a blank, a quote
    // inside is a character like any other.
    const hi = try writable(a, "label:", "say \"hi\" \\o/", false, &names);
    try testing.expectEqualStrings("label:\"say \\\"hi\\\" \\\\o/\"", hi.text);
    const w = struct {
        fn w(arena: Allocator, prefix: []const u8, v: []const u8) ![]const u8 {
            return (try writable(arena, prefix, v, false, &.{})).text;
        }
    }.w;
    try testing.expectEqualStrings("label:a\"b\\", try w(a, "label:", "a\"b\\"));
    // What would read otherwise: a leading quote or `=`; for a word, a
    // key, `-` or `@` too.
    try testing.expectEqualStrings("m:\"=x\"", try w(a, "m:", "=x"));
    try testing.expectEqualStrings("m:\"\\\"x\"", try w(a, "m:", "\"x"));
    try testing.expectEqualStrings("label:-x", try w(a, "label:", "-x"));
    try testing.expectEqualStrings("\"-x\"", try w(a, "", "-x"));
    try testing.expectEqualStrings("\"is:open\"", try w(a, "", "is:open"));
    // Each reads back as the value.
    for ([_][]const u8{ "say \"hi\" \\o/", "a\"b\\", "=x", "\"x", "-x", "is:open", "@a b" }) |v| {
        for ([_][]const u8{ "label:", "" }) |prefix| {
            var p: Parsed = .{};
            const t = parseTerms(try w(a, prefix, v), &p);
            try testing.expectEqual(@as(usize, 1), t.len);
            try testing.expectEqual(if (prefix.len == 0) Term.Key.word else .label, t[0].key);
            try testing.expect(!t[0].negate);
            try testing.expectEqualStrings(v, t[0].value);
            try testing.expect(p.values.problem(&.{}) == null);
        }
    }
}

test "parseTerms: a value in double quotes has its blanks" {
    var p: Parsed = .{};
    const text = "milestone:\"v1.0 Launch\" -label:\"needs review\" \"two words\" bug";
    const t = parseTerms(text, &p);
    try testing.expectEqual(@as(usize, 4), t.len);
    try testing.expectEqual(Term.Key.milestone, t[0].key);
    try testing.expectEqualStrings("v1.0 Launch", t[0].value);
    try testing.expect(!t[0].exact);
    try testing.expect(t[1].negate);
    try testing.expectEqualStrings("needs review", t[1].value);
    try testing.expectEqual(Term.Key.word, t[2].key);
    try testing.expectEqualStrings("two words", t[2].value);
    try testing.expectEqualStrings("bug", t[3].value);
    // Unclosed: to the end.
    const u = parseTerms("m:\"v1.0 La", &p);
    try testing.expectEqual(@as(usize, 1), u.len);
    try testing.expectEqualStrings("v1.0 La", u[0].value);
    // The cursor's term keeps its quotes together.
    const r = termAt("p:high m:\"v1.0 Launch\" bug", 14);
    try testing.expectEqual(@as(usize, 7), r.start);
    try testing.expectEqual(@as(usize, 22), r.end);
}

test "parseTerms: a quote opens only where a value starts" {
    var p: Parsed = .{};
    var buf: [problem_max]u8 = undefined;
    // Mid-value, a character: the rest of the filter stays terms.
    const mid = parseTerms("label:5\" p:high bug", &p);
    try testing.expectEqual(@as(usize, 3), mid.len);
    try testing.expectEqualStrings("5\"", mid[0].value);
    try testing.expectEqual(Term.Key.priority, mid[1].key);
    try testing.expectEqual(Range{ .start = 0, .end = 8 }, termAt("label:5\" p:high", 3));
    try testing.expectEqual(Range{ .start = 9, .end = 15 }, termAt("label:5\" p:high", 12));
    try testing.expect(problem(&buf, "label:5\" p:high") == null);
    // After `-`, `@`, `-@` and `milestone:=`.
    const t = parseTerms("-\"a b\" @\"c d@x.y\" -@\"e f\" m:=\"Q3 2027\" m:=v1", &p);
    try testing.expectEqual(@as(usize, 5), t.len);
    try testing.expect(t[0].negate and t[0].key == .word);
    try testing.expectEqualStrings("a b", t[0].value);
    try testing.expectEqualStrings("c d@x.y", t[1].value);
    try testing.expect(t[2].negate and t[2].key == .assignee);
    try testing.expectEqualStrings("e f", t[2].value);
    try testing.expect(t[3].exact and t[3].key == .milestone);
    try testing.expectEqualStrings("Q3 2027", t[3].value);
    try testing.expect(t[4].exact);
    try testing.expectEqualStrings("v1", t[4].value);
}

test "parseTerms: escapes in quotes, text after the closing one" {
    var p: Parsed = .{};
    var buf: [problem_max]u8 = undefined;
    const t = parseTerms("l:\"say \\\"hi\\\" \\\\o/\" l:a\\\"b \"x\\y\"", &p);
    try testing.expectEqual(@as(usize, 3), t.len);
    try testing.expectEqualStrings("say \"hi\" \\o/", t[0].value);
    // Outside quotes a backslash is a character; in them, before another
    // character too.
    try testing.expectEqualStrings("a\\\"b", t[1].value);
    try testing.expectEqualStrings("x\\y", t[2].value);
    // An escaped quote doesn't close it.
    try testing.expectEqual(Range{ .start = 0, .end = 9 }, termAt("l:\"a\\\" b\" c", 4));
    // Text after the closing quote: no part of the value, and said.
    const s = parseTerms("m:\"a b\"c p:high", &p);
    try testing.expectEqual(@as(usize, 2), s.len);
    try testing.expectEqualStrings("a b", s[0].value);
    try testing.expectEqualStrings(
        "\"a b\"c: text after the closing quote is no part of the value",
        problem(&buf, "m:\"a b\"c p:high").?,
    );
    // Escaped values past `max_escaped` bytes in all: said, as written.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(testing.allocator);
    for (0..2) |_| {
        try long.appendSlice(testing.allocator, " l:\"\\\"");
        try long.appendNTimes(testing.allocator, 'x', max_escaped / 2);
        try long.append(testing.allocator, '"');
    }
    try testing.expectStringStartsWith(problem(&buf, long.items).?, "quoted values with a");
}

test termAt {
    try testing.expectEqual(Range{ .start = 0, .end = 0 }, termAt("", 0));
    try testing.expectEqual(Range{ .start = 3, .end = 6 }, termAt("ab xyz", 4));
    try testing.expectEqual(Range{ .start = 0, .end = 2 }, termAt("ab xyz", 2));
    try testing.expectEqual(Range{ .start = 3, .end = 3 }, termAt("ab  x", 3));
    try testing.expectEqual(Range{ .start = 3, .end = 6 }, termAt("ab\txyz", 99));
}
