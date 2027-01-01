//! `.gitissuez`: the repository's own config, committed with the code in
//! git's config syntax (docs/config.md). It names the forges the issues are
//! mirrored to, the people behind their logins, the repository's views and
//! settings everyone shares. git config overrides it. It is repository
//! content, so it holds nothing executable and no secrets, and a mirror it
//! names is used only once this clone trusted its URL.

const std = @import("std");
const Allocator = std.mem.Allocator;
const gitconfig = @import("../format/gitconfig.zig");
const contract = @import("../backend/contract.zig");
const fields_fmt = @import("../format/fields.zig");
const patch_model = @import("../model/patch.zig");
const ic = @import("../import/contract.zig");
const settings_mod = @import("settings.zig");
const filter_mod = @import("filter.zig");
const milestone_filter = @import("milestone_filter.zig");

pub const file_name = ".gitissuez";

pub const Mirror = struct {
    /// The subsection: `[mirror "codeberg"]`.
    name: []const u8,
    /// `github:owner/repo`, `forgejo:owner/repo`, `gitea:owner/repo`; on
    /// another instance than the forge's default, its host first:
    /// `forgejo:git.example.com/owner/repo`.
    url: []const u8,
    /// A short name to show its issues' IDs by (`gh#40`) and to name it
    /// by, like the name; unique among the names and aliases.
    alias: ?[]const u8 = null,
    /// `[mirrors] default` names it (`primary`, its old name, too). The
    /// only mirror is the default without it: see `defaultMirror`.
    is_default: bool = false,

    /// The repository `url` names.
    pub fn repository(m: Mirror) ic.Repository.ParseError!ic.Repository {
        return ic.Repository.parseUrl(m.url);
    }

    /// What its issues' IDs are shown with: the alias, else the name.
    pub fn label(m: Mirror) []const u8 {
        return m.alias orelse m.name;
    }

    /// Named so: its name or its alias, ignoring case.
    pub fn isNamed(m: Mirror, name: []const u8) bool {
        if (std.ascii.eqlIgnoreCase(m.name, name)) return true;
        const a = m.alias orelse return false;
        return std.ascii.eqlIgnoreCase(a, name);
    }
};

pub const Login = struct {
    /// Lowercase, as git reads keys; compare it to a mirror's name
    /// ignoring case.
    mirror: []const u8,
    login: []const u8,
    /// Where `.gitissuez` says it; 0 when made elsewhere.
    line: u32 = 0,
};

pub const Person = struct {
    key: []const u8,
    name: ?[]const u8 = null,
    email: ?[]const u8 = null,
    /// Their login on each mirror, by the mirror's name.
    logins: []const Login = &.{},

    /// The login there: the first, when several are (an old account).
    pub fn loginOn(p: Person, mirror: []const u8) ?[]const u8 {
        for (p.logins) |l| if (std.ascii.eqlIgnoreCase(l.mirror, mirror)) return l.login;
        return null;
    }
};

/// A `[view "<name>"]`. `parse` gives what the file leaves out as the
/// view's default (`viewDefaults`).
pub const View = struct {
    name: []const u8,
    /// The tab's digit: `5` to `9` or `0`.
    key: ?u8 = null,
    shows: Shows,

    pub const Kind = enum { list, board, milestones, timeline };

    /// What it shows. Only milestones have their scopes and sorts, and
    /// only issues a `then` and a `tree`.
    pub const Shows = union(Kind) {
        list: Issues,
        board: Issues,
        milestones: Milestones,
        timeline: Issues,

        pub fn filter(s: Shows) []const u8 {
            return switch (s) {
                inline else => |x| x.filter,
            };
        }

        /// The issue views' part; null for milestones.
        pub fn issues(s: Shows) ?Issues {
            return switch (s) {
                .list, .board, .timeline => |x| x,
                .milestones => null,
            };
        }

        /// What is wrong with the filter (`filter.problem`,
        /// `milestone_filter.problem`); null when nothing is. In `buf`,
        /// of `filter.problem_max`.
        pub fn filterProblem(s: Shows, buf: []u8) ?[]const u8 {
            return switch (s) {
                .list, .board, .timeline => |x| filter_mod.problem(buf, x.filter),
                .milestones => |x| milestone_filter.problem(buf, x.filter),
            };
        }

        pub fn eql(a: Shows, b: Shows) bool {
            if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
            switch (a) {
                inline else => |x, tag| {
                    var y = @field(b, @tagName(tag));
                    if (!std.mem.eql(u8, x.filter, y.filter)) return false;
                    // Compared above: the rest is plain values.
                    y.filter = x.filter;
                    return std.meta.eql(x, y);
                },
            }
        }
    };

    pub const Issues = struct {
        /// `filter`'s text, like `label:bug -is:blocked`.
        filter: []const u8 = "",
        scope: filter_mod.Scope = .open,
        sort: filter_mod.SortKey,
        reverse: bool = false,
        /// Orders the issues equal in `sort`.
        then: ?filter_mod.SortKey = null,
        then_reverse: bool = false,
        /// Sub-issues under their parents (the list and the timeline).
        tree: bool = false,

        /// For `filter.rows` and `filter.board`.
        pub fn query(v: Issues) filter_mod.Query {
            return .{
                .scope = v.scope,
                .text = v.filter,
                .key = v.sort,
                .reverse = v.reverse,
                .then = v.then,
                .then_reverse = v.then_reverse,
                .tree = v.tree,
            };
        }
    };

    pub const Milestones = struct {
        /// `milestone_filter`'s text, like `is:at-risk`.
        filter: []const u8 = "",
        scope: milestone_filter.Scope = .open,
        sort: milestone_filter.SortKey = .due,
        reverse: bool = false,

        /// For `milestone_filter.rows`.
        pub fn query(v: Milestones) milestone_filter.Query {
            return .{ .scope = v.scope, .text = v.filter, .key = v.sort, .reverse = v.reverse };
        }
    };
};

pub const Deletions = enum { mirror, hub };

pub const Mirrors = struct {
    /// The mirror's name `default` (or `primary`) gives, by its name.
    /// Needed only with several mirrors: see `RepoConfig.defaultMirror`.
    default: ?[]const u8 = null,
    /// The file says `primary`, the old name of `default`; writing
    /// `default` drops it.
    legacy_primary: bool = false,
    deletions: Deletions = .mirror,
    /// More deletes than this in one run wait for `--confirm`.
    max_deletes: u32 = 10,
    max_writes: u32 = 500,
    priority_label: []const u8 = "priority:",
    workflow_label: []const u8 = "status:",
    /// The mirror whose numbers commit messages use (`Fixes #12`), by its
    /// name; null: the default mirror's.
    commit_numbers: ?[]const u8 = null,
    /// `default` (or `primary`) and `commitNumbers` as the file writes
    /// them: the mirror's name or its alias, in any case.
    default_written: ?[]const u8 = null,
    commit_numbers_written: ?[]const u8 = null,
};

/// `[patches]`: what is asked of a patch before it is merged, and where
/// one goes.
pub const Patches = struct {
    /// Approvals of the current revision, not the author's; null: it
    /// isn't said, so none.
    required_approvals: ?u32 = null,
    /// The branch a new patch is to be merged into; null: the one the
    /// remote's `HEAD` names.
    default_base: ?[]const u8 = null,

    pub fn rules(p: Patches) patch_model.Rules {
        return .{ .required_approvals = p.required_approvals orelse 0 };
    }
};

pub const RepoConfig = struct {
    mirrors: []const Mirror = &.{},
    settings: Mirrors = .{},
    patches: Patches = .{},
    people: []const Person = &.{},
    views: []const View = &.{},
    /// The `[issue]` settings it may set, as git config entries
    /// (`issue.workflowstates`), for `settings.fromConfig` under git's.
    issue: []const contract.ConfigEntry = &.{},
    /// What was skipped, by line.
    problems: []const gitconfig.Problem = &.{},

    /// The `[issue]` settings it sets, parsed, without git config's (which
    /// `settings.read` lays over them).
    pub fn issueSettings(c: RepoConfig, arena: Allocator) Allocator.Error!settings_mod.Settings {
        return settings_mod.fromConfig(arena, c.issue);
    }

    pub fn mirror(c: RepoConfig, name: []const u8) ?Mirror {
        for (c.mirrors) |m| if (std.mem.eql(u8, m.name, name)) return m;
        return null;
    }

    /// By its name, or its alias ignoring case.
    pub fn byNameOrAlias(c: RepoConfig, name: []const u8) ?Mirror {
        if (c.mirror(name)) |m| return m;
        for (c.mirrors) |m| if (m.isNamed(name)) return m;
        return null;
    }

    /// The mirror issues go to when one has to be picked (sending without
    /// push access, `#n`, links between forges): the only one, else the
    /// one `[mirrors] default` names; null with none, or several and no
    /// default.
    pub fn defaultMirror(c: RepoConfig) ?Mirror {
        return defaultOf(c.mirrors);
    }

    /// `defaultMirror` of a config's `mirrors`.
    pub fn defaultOf(mirrors: []const Mirror) ?Mirror {
        if (mirrors.len == 1) return mirrors[0];
        for (mirrors) |m| if (m.is_default) return m;
        return null;
    }

    /// The mirror whose numbers commit messages use: `commitNumbers`,
    /// else the default.
    pub fn commitNumbersMirror(c: RepoConfig) ?Mirror {
        if (c.settings.commit_numbers) |n| return c.mirror(n);
        return c.defaultMirror();
    }

    /// The person with this login on `mirror_name`, any of theirs there.
    pub fn personOn(c: RepoConfig, mirror_name: []const u8, login: []const u8) ?Person {
        for (c.people) |p| for (p.logins) |l| {
            if (!std.ascii.eqlIgnoreCase(l.mirror, mirror_name)) continue;
            if (std.ascii.eqlIgnoreCase(l.login, login)) return p;
        };
        return null;
    }

    pub fn personByEmail(c: RepoConfig, email: []const u8) ?Person {
        for (c.people) |p| if (p.email) |e| {
            if (std.ascii.eqlIgnoreCase(e, email)) return p;
        };
        return null;
    }
};

/// The `[issue]` keys `.gitissuez` may set; the others stay git config's.
const shared_issue_keys = [_][]const u8{
    "workflowstates", "donestates", "workdays", "hoursperday",
};

const Problems = std.ArrayList(gitconfig.Problem);

pub fn parse(arena: Allocator, text: []const u8) Allocator.Error!RepoConfig {
    const p = try gitconfig.parse(arena, text);
    var problems: Problems = .empty;
    try problems.appendSlice(arena, p.problems);
    var mirrors: std.ArrayList(Mirror) = .empty;
    var people: std.ArrayList(Person) = .empty;
    var views: std.ArrayList(gitconfig.Entry) = .empty;
    var issue: std.ArrayList(contract.ConfigEntry) = .empty;
    var out: RepoConfig = .{};
    // Keys that name a mirror, checked once every mirror is known.
    var names: std.ArrayList(gitconfig.Entry) = .empty;
    for (p.entries) |e| {
        const Section = enum { mirror, mirrors, person, view, issue, patches };
        const section = std.meta.stringToEnum(Section, e.section) orelse {
            try unknown(arena, &problems, e);
            continue;
        };
        const named = section == .mirror or section == .person or section == .view;
        if (named != (e.subsection != null)) {
            const msg = if (named) "this section needs a name" else "this section takes no name";
            try problems.append(arena, .{ .line = e.line, .message = msg });
            continue;
        }
        switch (section) {
            .mirror => try mirrorKey(arena, &problems, &mirrors, e),
            .mirrors => {
                try mirrorsKey(arena, &problems, &out.settings, e);
                if (std.mem.eql(u8, e.key, "default") or std.mem.eql(u8, e.key, "primary") or
                    std.mem.eql(u8, e.key, "commitnumbers")) try names.append(arena, e);
            },
            .person => try personKey(arena, &people, e),
            .view => try views.append(arena, e),
            .issue => try issueKey(arena, &problems, &issue, e),
            .patches => try patchesKey(arena, &problems, &out.patches, e),
        }
    }
    try invalidNames(arena, &problems, &mirrors);
    try caseOnlyNames(arena, &problems, &mirrors);
    for (mirrors.items) |m| if (m.url.len == 0)
        try problems.append(arena, .{ .line = 0, .message = "a mirror without url" });
    try duplicateLogins(arena, &problems, people.items);
    try duplicateAliases(arena, &problems, mirrors.items);
    // `default` wins over `primary`, its old name, wherever they are.
    var has_default = false;
    for (names.items) |e| {
        if (std.mem.eql(u8, e.key, "default")) has_default = true;
    }
    out.settings.default = null;
    out.settings.commit_numbers = null;
    for (names.items) |e| {
        const m = for (mirrors.items) |*m| {
            if (m.isNamed(e.value)) break m;
        } else {
            try bad(arena, &problems, e, "the name of a [mirror]");
            continue;
        };
        if (std.mem.eql(u8, e.key, "commitnumbers")) {
            out.settings.commit_numbers = m.name;
            out.settings.commit_numbers_written = e.value;
            continue;
        }
        if (std.mem.eql(u8, e.key, "primary")) {
            out.settings.legacy_primary = true;
            if (has_default) continue;
        }
        for (mirrors.items) |*x| x.is_default = false;
        m.is_default = true;
        out.settings.default = m.name;
        out.settings.default_written = e.value;
    }
    out.mirrors = mirrors.items;
    out.people = people.items;
    out.views = try viewsOf(arena, &problems, views.items);
    out.issue = issue.items;
    out.problems = problems.items;
    return out;
}

fn mirrorKey(
    arena: Allocator,
    problems: *Problems,
    list: *std.ArrayList(Mirror),
    e: gitconfig.Entry,
) Allocator.Error!void {
    const m = for (list.items) |*x| {
        if (std.mem.eql(u8, x.name, e.subsection.?)) break x;
    } else blk: {
        try list.append(arena, .{ .name = e.subsection.?, .url = "" });
        break :blk &list.items[list.items.len - 1];
    };
    const Key = enum { url, alias };
    switch (std.meta.stringToEnum(Key, e.key) orelse return unknown(arena, problems, e)) {
        .url => m.url = e.value,
        .alias => {
            if (!validMirrorName(e.value))
                return bad(arena, problems, e, "a letter, then letters, digits and -");
            m.alias = e.value;
        },
    }
}

/// A `[mirror]` whose name `readableMirrorName` refuses is dropped: a
/// cloned repository's file must not hand shell completion anything but a
/// plain word.
fn invalidNames(
    arena: Allocator,
    problems: *Problems,
    mirrors: *std.ArrayList(Mirror),
) Allocator.Error!void {
    var i: usize = 0;
    while (i < mirrors.items.len) {
        const m = mirrors.items[i];
        if (readableMirrorName(m.name)) {
            i += 1;
            continue;
        }
        try problems.append(arena, .{
            .line = 0,
            .message = try std.fmt.allocPrint(
                arena,
                "[mirror \"{f}\"] is ignored: a name is letters, digits, -, _ and .",
                .{std.zig.fmtString(m.name)},
            ),
        });
        _ = mirrors.orderedRemove(i);
    }
}

/// A `[mirror]` whose name differs from an earlier one's only in case:
/// names are looked up ignoring case (`Mirror.isNamed`), so the later one
/// is dropped.
fn caseOnlyNames(
    arena: Allocator,
    problems: *Problems,
    mirrors: *std.ArrayList(Mirror),
) Allocator.Error!void {
    var i: usize = 0;
    while (i < mirrors.items.len) {
        const m = mirrors.items[i];
        const earlier = for (mirrors.items[0..i]) |o| {
            if (std.ascii.eqlIgnoreCase(o.name, m.name)) break o;
        } else {
            i += 1;
            continue;
        };
        try problems.append(arena, .{
            .line = 0,
            .message = try std.fmt.allocPrint(
                arena,
                "[mirror \"{s}\"] is ignored: [mirror \"{s}\"] has that name " ++
                    "(names ignore case)",
                .{ m.name, earlier.name },
            ),
        });
        _ = mirrors.orderedRemove(i);
    }
}

/// An alias that is another mirror's name or alias: the later one loses
/// it.
fn duplicateAliases(
    arena: Allocator,
    problems: *Problems,
    mirrors: []Mirror,
) Allocator.Error!void {
    for (mirrors, 0..) |*m, i| {
        const a = m.alias orelse continue;
        for (mirrors, 0..) |o, j| {
            if (i == j) continue;
            const clash = std.ascii.eqlIgnoreCase(o.name, a) or
                (j < i and o.alias != null and std.ascii.eqlIgnoreCase(o.alias.?, a));
            if (!clash) continue;
            try problems.append(arena, .{
                .line = 0,
                .message = try std.fmt.allocPrint(
                    arena,
                    "mirror.{s}.alias {s} names [mirror \"{s}\"] already",
                    .{ m.name, a, o.name },
                ),
            });
            m.alias = null;
            break;
        }
    }
}

fn patchesKey(
    arena: Allocator,
    problems: *Problems,
    p: *Patches,
    e: gitconfig.Entry,
) Allocator.Error!void {
    const Key = enum { requiredapprovals, defaultbase };
    switch (std.meta.stringToEnum(Key, e.key) orelse return unknown(arena, problems, e)) {
        .requiredapprovals => p.required_approvals = number(e.value) orelse
            return bad(arena, problems, e, "a number"),
        .defaultbase => {
            if (!fields_fmt.isWritableRef(e.value)) return bad(arena, problems, e, "a branch");
            p.default_base = e.value;
        },
    }
}

fn mirrorsKey(
    arena: Allocator,
    problems: *Problems,
    s: *Mirrors,
    e: gitconfig.Entry,
) Allocator.Error!void {
    const Key = enum {
        default,
        primary,
        deletions,
        maxdeletes,
        maxwrites,
        prioritylabel,
        workflowlabel,
        commitnumbers,
    };
    switch (std.meta.stringToEnum(Key, e.key) orelse return unknown(arena, problems, e)) {
        // Checked and set once every mirror is known.
        .default, .primary => {},
        .deletions => s.deletions = std.meta.stringToEnum(Deletions, e.value) orelse
            return bad(arena, problems, e, "mirror or hub"),
        .maxdeletes => s.max_deletes = number(e.value) orelse
            return bad(arena, problems, e, "a number"),
        .maxwrites => s.max_writes = number(e.value) orelse
            return bad(arena, problems, e, "a number"),
        .prioritylabel => s.priority_label = e.value,
        .workflowlabel => s.workflow_label = e.value,
        .commitnumbers => {},
    }
}

fn personKey(
    arena: Allocator,
    list: *std.ArrayList(Person),
    e: gitconfig.Entry,
) Allocator.Error!void {
    const pe = for (list.items) |*x| {
        if (std.mem.eql(u8, x.key, e.subsection.?)) break x;
    } else blk: {
        try list.append(arena, .{ .key = e.subsection.? });
        break :blk &list.items[list.items.len - 1];
    };
    if (std.mem.eql(u8, e.key, "name")) {
        pe.name = e.value;
    } else if (std.mem.eql(u8, e.key, "email")) {
        pe.email = e.value;
    } else {
        // Any other key is a mirror's name: the login there.
        var logins: std.ArrayList(Login) = .empty;
        try logins.appendSlice(arena, pe.logins);
        try logins.append(arena, .{ .mirror = e.key, .login = e.value, .line = e.line });
        pe.logins = logins.items;
    }
}

/// The views of the file's `[view]` keys, in its order. What a view is
/// decides what its other keys take, so it is read first.
fn viewsOf(
    arena: Allocator,
    problems: *Problems,
    entries: []const gitconfig.Entry,
) Allocator.Error![]const View {
    var out: std.ArrayList(View) = .empty;
    for (entries, 0..) |first, n| {
        const name = first.subsection.?;
        const seen = for (entries[0..n]) |e| {
            if (std.mem.eql(u8, e.subsection.?, name)) break true;
        } else false;
        if (seen) continue;
        if (!validViewName(name)) {
            const msg = "a view's name is one line of at most 32 bytes";
            try problems.append(arena, .{ .line = first.line, .message = msg });
            continue;
        }
        var kind: ?View.Kind = .list;
        for (entries[n..]) |e| if (isKeyOf(e, name, "view")) {
            kind = std.meta.stringToEnum(View.Kind, e.value);
            if (kind == null) try bad(arena, problems, e, "list, board, milestones or timeline");
        };
        // One a newer version adds, or a typo: nothing to show it as.
        var v: View = .{ .name = name, .shows = viewDefaults(kind orelse continue) };
        for (entries[n..]) |e| if (std.mem.eql(u8, e.subsection.?, name)) {
            try viewKey(arena, problems, &v, e);
        };
        switch (v.shows) {
            .list, .board, .timeline => |*x| if (x.then == null) {
                x.then_reverse = false;
            },
            .milestones => {},
        }
        try out.append(arena, v);
    }
    return out.items;
}

fn isKeyOf(e: gitconfig.Entry, view: []const u8, key: []const u8) bool {
    return std.mem.eql(u8, e.subsection.?, view) and std.mem.eql(u8, e.key, key);
}

/// A key of `v`; a value it doesn't take is a problem, and `v` keeps its
/// own.
fn viewKey(
    arena: Allocator,
    problems: *Problems,
    v: *View,
    e: gitconfig.Entry,
) Allocator.Error!void {
    const Key = enum { key, view, filter, scope, sort, reverse, then, thenreverse, tree };
    const key = std.meta.stringToEnum(Key, e.key) orelse return unknown(arena, problems, e);
    const flag = "true or false";
    switch (key) {
        .view => {},
        .key => if (e.value.len == 1 and validViewKey(e.value[0])) {
            v.key = e.value[0];
        } else return bad(arena, problems, e, "5 to 9 or 0"),
        .filter, .scope, .sort, .reverse => switch (v.shows) {
            inline else => |*x| switch (key) {
                .filter => {
                    x.filter = e.value;
                    // Kept: it matches nothing, as where it was written.
                    var buf: [filter_mod.problem_max]u8 = undefined;
                    const why = v.shows.filterProblem(&buf) orelse return;
                    const msg = try std.fmt.allocPrint(arena, "wrong: {s}", .{why});
                    try bad(arena, problems, e, msg);
                },
                .scope => try enumKey(arena, problems, @TypeOf(x.scope), &x.scope, e),
                .sort => try enumKey(arena, problems, @TypeOf(x.sort), &x.sort, e),
                .reverse => x.reverse = parseFlag(e.value) orelse
                    return bad(arena, problems, e, flag),
                else => unreachable,
            },
        },
        .then, .thenreverse, .tree => switch (v.shows) {
            .list, .board, .timeline => |*x| switch (key) {
                // Written empty: none.
                .then => if (e.value.len == 0) {
                    x.then = null;
                } else {
                    var then: filter_mod.SortKey = undefined;
                    if (!try enumKeyOk(arena, problems, filter_mod.SortKey, &then, e)) return;
                    x.then = then;
                },
                .thenreverse => x.then_reverse = parseFlag(e.value) orelse
                    return bad(arena, problems, e, flag),
                .tree => x.tree = parseFlag(e.value) orelse return bad(arena, problems, e, flag),
                else => unreachable,
            },
            .milestones => return bad(arena, problems, e, "not for a milestones view"),
        },
    }
}

fn enumKey(
    arena: Allocator,
    problems: *Problems,
    comptime E: type,
    to: *E,
    e: gitconfig.Entry,
) Allocator.Error!void {
    _ = try enumKeyOk(arena, problems, E, to, e);
}

/// False, and `to` as it was, when `e` isn't one of `E`'s.
fn enumKeyOk(
    arena: Allocator,
    problems: *Problems,
    comptime E: type,
    to: *E,
    e: gitconfig.Entry,
) Allocator.Error!bool {
    if (std.meta.stringToEnum(E, e.value)) |x| {
        to.* = x;
        return true;
    }
    const want = comptime blk: {
        var text: []const u8 = "one of ";
        for (std.enums.values(E), 0..) |x, n| text = text ++ (if (n > 0) ", " else "") ++
            @tagName(x);
        break :blk text;
    };
    try bad(arena, problems, e, want);
    return false;
}

fn issueKey(
    arena: Allocator,
    problems: *Problems,
    list: *std.ArrayList(contract.ConfigEntry),
    e: gitconfig.Entry,
) Allocator.Error!void {
    for (shared_issue_keys) |k| if (std.mem.eql(u8, e.key, k)) {
        try list.append(arena, .{
            .key = try std.fmt.allocPrint(arena, "issue.{s}", .{k}),
            .value = e.value,
        });
        return;
    };
    try problems.append(arena, .{
        .line = e.line,
        .message = "only issue.workflowStates, doneStates, workDays and hoursPerDay " ++
            "may be set here",
    });
}

fn bad(
    arena: Allocator,
    problems: *Problems,
    e: gitconfig.Entry,
    want: []const u8,
) Allocator.Error!void {
    try problems.append(arena, .{
        .line = e.line,
        .message = try std.fmt.allocPrint(arena, "{s}.{s} is {s}", .{ e.section, e.key, want }),
    });
}

/// A login on one mirror under two people: the first one gets it,
/// which the second's author didn't mean.
fn duplicateLogins(
    arena: Allocator,
    problems: *Problems,
    people: []const Person,
) Allocator.Error!void {
    var owner: std.StringHashMapUnmanaged([]const u8) = .empty;
    for (people) |p| for (p.logins) |l| {
        const key = try std.ascii.allocLowerString(
            arena,
            try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ l.mirror, l.login }),
        );
        const gop = try owner.getOrPut(arena, key);
        if (!gop.found_existing) {
            gop.value_ptr.* = p.key;
        } else if (!std.mem.eql(u8, gop.value_ptr.*, p.key)) {
            try problems.append(arena, .{
                .line = l.line,
                .message = try std.fmt.allocPrint(
                    arena,
                    "{s} on {s} is [person \"{s}\"]'s already",
                    .{ l.login, l.mirror, gop.value_ptr.* },
                ),
            });
        }
    };
}

fn unknown(arena: Allocator, problems: *Problems, e: gitconfig.Entry) Allocator.Error!void {
    try problems.append(arena, .{
        .line = e.line,
        .message = try std.fmt.allocPrint(arena, "unknown key {s}.{s}", .{ e.section, e.key }),
    });
}

/// git's booleans; null for anything else.
fn parseFlag(v: []const u8) ?bool {
    for ([_][]const u8{ "true", "yes", "on", "1" }) |t| {
        if (std.ascii.eqlIgnoreCase(v, t)) return true;
    }
    for ([_][]const u8{ "false", "no", "off", "0", "" }) |t| {
        if (std.ascii.eqlIgnoreCase(v, t)) return false;
    }
    return null;
}

fn number(v: []const u8) ?u32 {
    return std.fmt.parseInt(u32, v, 10) catch null;
}

/// The repository's `.gitissuez`: the work tree's, else `HEAD`'s, through
/// the backend's `repoFile` (GitProcess, GitSim). Null without one.
pub fn load(
    comptime B: type,
    arena: Allocator,
    backend: *B,
) (B.Error || Allocator.Error)!?RepoConfig {
    if (!@hasDecl(B, "repoFile")) return null;
    const text = (try backend.repoFile(arena, file_name)) orelse return null;
    return try parse(arena, text);
}

/// A change to `.gitissuez` (`editFile`).
pub const Edit = gitconfig.Edit;

pub const EditFileError = gitconfig.EditError || error{
    /// A bare clone: there is no `.gitissuez` to write.
    NoWorkTree,
};

/// The work tree's `.gitissuez` with `edits`, keeping its comments, order
/// and spacing (`gitconfig.edit`); made when there is none. Write only
/// what differs from the defaults: a value equal to one is better unset.
pub fn editFile(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    edits: []const Edit,
) (B.Error || EditFileError)!void {
    if (!@hasDecl(B, "writeRepoFile")) return error.NoWorkTree;
    const text = (try backend.repoFile(arena, file_name)) orelse "";
    const out = try gitconfig.edit(arena, text, edits);
    if (!try backend.writeRepoFile(arena, file_name, out)) return error.NoWorkTree;
}

/// A name a mirror can have: it names a `[mirror]`, the mirror's state
/// ref, and a key of each `[person]`, so a letter, then letters, digits
/// and `-`, at most 64.
pub fn validMirrorName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isAlphabetic(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return true;
}

/// A name a `[mirror]` written by hand may have, wider than
/// `validMirrorName` as 0.9 took them (`my_forge`, `codeberg.org`): letters,
/// digits, `-`, `_` and `.`, as its state ref takes them (not first `-` or
/// `.`, no `..`). Nothing in it a shell expands.
pub fn readableMirrorName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-' or name[0] == '.') return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.')
        return false;
    return !std.mem.endsWith(u8, name, ".lock") and std.mem.find(u8, name, "..") == null;
}

/// What `proposeMirror` makes of what was typed or pasted.
pub const Proposal = union(enum) {
    /// The mirror to add: its `url`, and a name for it.
    mirror: struct { name: []const u8, url: []const u8 },
    /// A host no forge is known for: which runs it? Then again, with it.
    which_forge: []const u8,
    /// That repository is a mirror already, by this name.
    already: []const u8,
};

/// A mirror from an address (`parseAddress`), with a name from its host
/// (github, codeberg, gitea, else the host's own) that no mirror has yet.
pub fn proposeMirror(
    arena: Allocator,
    cfg: RepoConfig,
    input: []const u8,
    forge_given: ?ic.Forge,
) (Allocator.Error || error{InvalidUrl})!Proposal {
    const r = switch (try parseAddress(arena, input, forge_given)) {
        .repository => |r| r,
        .which_forge => |web| return .{ .which_forge = web.host },
    };
    const want = try r.canonical(arena);
    for (cfg.mirrors) |m| {
        const there = m.repository() catch continue;
        if (std.mem.eql(u8, try there.canonical(arena), want)) return .{ .already = m.name };
    }
    const url = try std.fmt.allocPrint(arena, "{f}", .{std.fmt.alt(r, .formatAddress)});
    return .{ .mirror = .{ .name = try freeName(arena, cfg, hostName(r.host)), .url = url } };
}

/// What an address names (`parseAddress`).
pub const Address = union(enum) {
    repository: ic.Repository,
    /// On a host no forge is known for: which runs it? Then again, with it.
    which_forge: WebRepository,
};

/// The repository an address names, as `.gitissuez` and the commands
/// take one: a web or git URL (`https://codeberg.org/acme/app`,
/// `git@github.com:acme/app.git`, `ssh://git@host:2222/acme/app`, a link
/// into it) or `forge:owner/repo`, `forge:host/owner/repo`.
pub fn parseAddress(
    arena: Allocator,
    input: []const u8,
    forge_given: ?ic.Forge,
) (Allocator.Error || error{InvalidUrl})!Address {
    const text = std.mem.trim(u8, input, " \t\r\n");
    if (std.mem.find(u8, text, "://") == null and !scpLike(text))
        return .{ .repository = ic.Repository.parseUrl(text) catch return error.InvalidUrl };
    const web = try webRepository(arena, text);
    const forge = ic.Forge.ofHost(web.host) orelse forge_given orelse
        return .{ .which_forge = web };
    // Checked as a mirror's url is.
    const url = try std.fmt.allocPrint(arena, "{s}:{s}/{s}/{s}", .{
        forge.prefix(), web.host, web.owner, web.name,
    });
    return .{ .repository = ic.Repository.parseUrl(url) catch return error.InvalidUrl };
}

/// `git@host:owner/repo`: scp's form, as git takes it.
fn scpLike(text: []const u8) bool {
    const at = std.mem.findScalar(u8, text, '@') orelse return false;
    const colon = std.mem.findScalarPos(u8, text, at, ':') orelse return false;
    return std.mem.findScalar(u8, text[0..at], '/') == null and colon + 1 < text.len;
}

pub const WebRepository = struct { host: []const u8, owner: []const u8, name: []const u8 };

fn webRepository(
    arena: Allocator,
    text: []const u8,
) (Allocator.Error || error{InvalidUrl})!WebRepository {
    var host: []const u8 = undefined;
    var path: []const u8 = undefined;
    if (std.mem.find(u8, text, "://")) |p| {
        const ssh = std.ascii.startsWithIgnoreCase(text, "ssh://") or
            std.ascii.startsWithIgnoreCase(text, "git+ssh://");
        var rest = text[p + 3 ..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse return error.InvalidUrl;
        host = rest[0..slash];
        path = rest[slash + 1 ..];
        if (std.mem.findScalarLast(u8, host, '@')) |at| host = host[at + 1 ..];
        // An ssh URL's port is ssh's, not the web's.
        if (ssh) if (std.mem.findScalar(u8, host, ':')) |c| {
            host = host[0..c];
        };
    } else {
        const at = std.mem.findScalar(u8, text, '@').?;
        const colon = std.mem.findScalarPos(u8, text, at, ':').?;
        host = text[at + 1 .. colon];
        path = text[colon + 1 ..];
    }
    if (std.mem.findAny(u8, path, "?#")) |q| path = path[0..q];
    // A link into the repository (an issue, a file): the repository.
    for ([_][]const u8{ "/-/", "/issues", "/pulls", "/pull/", "/src/", "/tree/", "/blob/" }) |cut| {
        if (std.mem.find(u8, path, cut)) |c| path = path[0..c];
    }
    path = std.mem.trim(u8, path, "/");
    if (std.mem.endsWith(u8, path, ".git")) path = path[0 .. path.len - 4];
    const last = std.mem.findScalarLast(u8, path, '/') orelse return error.InvalidUrl;
    const name = path[last + 1 ..];
    const before = path[0..last];
    const owner_at = if (std.mem.findScalarLast(u8, before, '/')) |s| s + 1 else 0;
    const owner = before[owner_at..];
    // Anything before the owner is the instance's own path.
    if (owner_at > 0) {
        host = try std.fmt.allocPrint(arena, "{s}/{s}", .{ host, before[0 .. owner_at - 1] });
    }
    if (host.len == 0 or owner.len == 0 or name.len == 0) return error.InvalidUrl;
    const lower_host = try arena.dupe(u8, host);
    for (lower_host) |*c| c.* = std.ascii.toLower(c.*);
    return .{ .host = lower_host, .owner = owner, .name = name };
}

/// github, codeberg, gitea; else the host's first word that says more
/// than `git` or `www`.
fn hostName(host_in: []const u8) []const u8 {
    var host = host_in;
    if (std.mem.findAny(u8, host, ":/")) |c| host = host[0..c];
    var it = std.mem.splitScalar(u8, host, '.');
    const first = it.first();
    if (!std.mem.eql(u8, first, "git") and !std.mem.eql(u8, first, "www") and
        !std.mem.eql(u8, first, "code")) return first;
    return it.next() orelse first;
}

fn freeName(arena: Allocator, cfg: RepoConfig, wish: []const u8) Allocator.Error![]const u8 {
    var base: std.ArrayList(u8) = .empty;
    for (wish) |c| {
        const lc = std.ascii.toLower(c);
        if (std.ascii.isAlphanumeric(lc) or lc == '-') try base.append(arena, lc);
    }
    while (base.items.len > 0 and !std.ascii.isAlphabetic(base.items[0])) _ = base.orderedRemove(0);
    if (base.items.len == 0) try base.appendSlice(arena, "forge");
    if (base.items.len > 60) base.shrinkRetainingCapacity(60);
    var name: []const u8 = base.items;
    var n: u32 = 2;
    while (cfg.byNameOrAlias(name) != null) : (n += 1) {
        name = try std.fmt.allocPrint(arena, "{s}-{d}", .{ base.items, n });
    }
    return name;
}

/// A `[mirror]` to add.
pub fn addMirror(name: []const u8, url: []const u8) Edit {
    return .{ .set = .{ .section = "mirror", .subsection = name, .key = "url", .value = url } };
}

/// What adding a mirror writes: `[mirrors] default` when asked, or when it
/// is the second and none is the default yet (the first stays where its
/// issues went); then the mirror, with its alias.
pub fn addMirrorEdits(
    arena: Allocator,
    cfg: RepoConfig,
    name: []const u8,
    url: []const u8,
    alias: ?[]const u8,
    make_default: bool,
) Allocator.Error![]const Edit {
    var out: std.ArrayList(Edit) = .empty;
    // `[mirrors]` first: a new file then starts with it.
    // The only one is the default without saying so.
    const default: ?[]const u8 = if (make_default and cfg.mirrors.len > 0)
        name
    else if (cfg.mirrors.len == 1 and cfg.settings.default == null)
        cfg.mirrors[0].name
    else
        null;
    if (default) |d| {
        try out.append(arena, .{ .set = .{ .section = "mirrors", .key = "default", .value = d } });
        if (cfg.settings.legacy_primary)
            try out.append(arena, .{ .unset = .{ .section = "mirrors", .key = "primary" } });
    }
    try out.append(arena, addMirror(name, url));
    if (alias) |a| try out.append(arena, aliasEdit(name, a));
    return out.items;
}

/// A mirror's alias as `alias`; "" removes it.
pub fn aliasEdit(name: []const u8, alias: []const u8) Edit {
    if (alias.len == 0)
        return .{ .unset = .{ .section = "mirror", .subsection = name, .key = "alias" } };
    return .{ .set = .{ .section = "mirror", .subsection = name, .key = "alias", .value = alias } };
}

/// Mirror `name`'s alias as `alias` ("" removes it), and the `[mirrors]`
/// settings that named it by its old alias renamed: to the new alias,
/// else its name, so they don't name nothing.
pub fn aliasEdits(
    arena: Allocator,
    cfg: RepoConfig,
    name: []const u8,
    alias: []const u8,
) Allocator.Error![]const Edit {
    var out: std.ArrayList(Edit) = .empty;
    try out.append(arena, aliasEdit(name, alias));
    const m = cfg.mirror(name) orelse return out.items;
    const old = m.alias orelse return out.items;
    const label = if (alias.len > 0) alias else name;
    const s = cfg.settings;
    if (namesBy(s.default, s.default_written, name, old)) {
        try out.append(arena, .{
            .set = .{ .section = "mirrors", .key = "default", .value = label },
        });
        if (s.legacy_primary)
            try out.append(arena, .{ .unset = .{ .section = "mirrors", .key = "primary" } });
    }
    if (namesBy(s.commit_numbers, s.commit_numbers_written, name, old)) try out.append(
        arena,
        .{ .set = .{ .section = "mirrors", .key = "commitNumbers", .value = label } },
    );
    return out.items;
}

/// A setting naming mirror `name` (`mirror`) as `alias` (`written`).
fn namesBy(mirror: ?[]const u8, written: ?[]const u8, name: []const u8, alias: []const u8) bool {
    const m = mirror orelse return false;
    const w = written orelse return false;
    return std.mem.eql(u8, m, name) and std.ascii.eqlIgnoreCase(w, alias);
}

/// Whether `alias` can be mirror `name`'s: a valid name, and no other
/// mirror's name or alias.
pub fn aliasFree(cfg: RepoConfig, name: []const u8, alias: []const u8) bool {
    if (alias.len == 0) return true;
    if (!validMirrorName(alias)) return false;
    for (cfg.mirrors) |m| {
        if (std.mem.eql(u8, m.name, name)) continue;
        if (std.ascii.eqlIgnoreCase(m.name, alias)) return false;
        if (m.alias) |a| if (std.ascii.eqlIgnoreCase(a, alias)) return false;
    }
    return true;
}

/// A `[mirror]` to remove, and what names it: `[mirrors]` default and
/// commitNumbers, the people's logins on it. With one mirror left, no
/// default is needed: that one is.
/// Why a mirror can't be added as given (`checkNewMirror`).
pub const NewMirrorError = error{
    /// Not a letter, then letters, digits and `-`, at most 64.
    InvalidName,
    /// Not a valid name, or another mirror's name or alias, or its own name.
    InvalidAlias,
    /// A mirror has that name or alias already.
    NameTaken,
};

/// The checks `git issue mirror add` makes before `addMirrorEdits`.
pub fn checkNewMirror(cfg: RepoConfig, name: []const u8, alias: ?[]const u8) NewMirrorError!void {
    if (!validMirrorName(name)) return error.InvalidName;
    if (alias) |a| if (!aliasFree(cfg, name, a) or std.ascii.eqlIgnoreCase(a, name))
        return error.InvalidAlias;
    if (cfg.byNameOrAlias(name) != null) return error.NameTaken;
}

pub const UrlError = error{
    MirrorNotFound,
    /// Not a repository's address: a web or git URL, or `github:owner/repo`.
    InvalidUrl,
    /// A host no forge is known for: give it as `forgejo:host/owner/repo`.
    UnknownInstance,
    /// Another mirror is that repository.
    RepositoryTaken,
};

/// A mirror's `url` set to the repository `input` names (any form
/// `parseAddress` takes), written in `.gitissuez`'s form. Null: it is that
/// one already. The mirror keeps its name, state and people; a clone that
/// trusted the old URL has to trust it again.
pub fn urlEdit(
    arena: Allocator,
    cfg: RepoConfig,
    name: []const u8,
    input: []const u8,
) (Allocator.Error || UrlError)!?Edit {
    if (cfg.mirror(name) == null) return error.MirrorNotFound;
    const url = switch (try proposeMirror(arena, cfg, input, null)) {
        .mirror => |m| m.url,
        .already => |other| {
            if (std.mem.eql(u8, other, name)) return null;
            return error.RepositoryTaken;
        },
        .which_forge => return error.UnknownInstance,
    };
    return .{ .set = .{ .section = "mirror", .subsection = name, .key = "url", .value = url } };
}

pub fn removeMirror(
    arena: Allocator,
    cfg: RepoConfig,
    name: []const u8,
) Allocator.Error![]const Edit {
    var out: std.ArrayList(Edit) = .empty;
    try out.append(arena, .{ .remove_section = .{ .section = "mirror", .subsection = name } });
    const names_it = if (cfg.settings.default) |d| std.mem.eql(u8, d, name) else false;
    if (names_it or (cfg.settings.default != null and cfg.mirrors.len <= 2)) {
        try out.append(arena, .{ .unset = .{ .section = "mirrors", .key = "default" } });
        if (cfg.settings.legacy_primary)
            try out.append(arena, .{ .unset = .{ .section = "mirrors", .key = "primary" } });
    }
    if (cfg.settings.commit_numbers) |c| if (std.mem.eql(u8, c, name))
        try out.append(arena, .{ .unset = .{ .section = "mirrors", .key = "commitNumbers" } });
    for (cfg.people) |p| if (p.loginOn(name) != null)
        try out.append(arena, .{
            .unset = .{ .section = "person", .subsection = p.key, .key = name },
        });
    return out.items;
}

/// A `[mirrors]` setting, with its default.
pub const Setting = enum {
    /// `default`: the mirror issues go to when there are several.
    default_mirror,
    commit_numbers,
    deletions,
    max_deletes,
    max_writes,
    priority_label,
    workflow_label,

    pub fn key(s: Setting) []const u8 {
        return switch (s) {
            .default_mirror => "default",
            .commit_numbers => "commitNumbers",
            .deletions => "deletions",
            .max_deletes => "maxDeletes",
            .max_writes => "maxWrites",
            .priority_label => "priorityLabel",
            .workflow_label => "workflowLabel",
        };
    }

    /// The value when unset; "" for none (no default mirror, or the only
    /// one; commit numbers the default mirror's).
    pub fn default(s: Setting) []const u8 {
        return switch (s) {
            .default_mirror, .commit_numbers => "",
            .deletions => "mirror",
            .max_deletes => "10",
            .max_writes => "500",
            .priority_label => "priority:",
            .workflow_label => "status:",
        };
    }

    /// Its value now, as text ("" for none).
    pub fn current(s: Setting, arena: Allocator, m: Mirrors) Allocator.Error![]const u8 {
        return switch (s) {
            .default_mirror => m.default orelse "",
            .commit_numbers => m.commit_numbers orelse "",
            .deletions => @tagName(m.deletions),
            .max_deletes => std.fmt.allocPrint(arena, "{d}", .{m.max_deletes}),
            .max_writes => std.fmt.allocPrint(arena, "{d}", .{m.max_writes}),
            .priority_label => m.priority_label,
            .workflow_label => m.workflow_label,
        };
    }
};

/// The setting as `value`: unset when it is the default (so the default
/// can improve later), else set. InvalidValue: not one it takes.
pub fn settingEdit(cfg: RepoConfig, s: Setting, value_in: []const u8) error{InvalidValue}!Edit {
    const value = std.mem.trim(u8, value_in, " \t");
    switch (s) {
        .default_mirror, .commit_numbers => if (value.len > 0 and cfg.mirror(value) == null)
            return error.InvalidValue,
        .deletions => if (!std.mem.eql(u8, value, "mirror") and !std.mem.eql(u8, value, "hub"))
            return error.InvalidValue,
        .max_deletes, .max_writes => {
            const n = std.fmt.parseInt(u32, value, 10) catch return error.InvalidValue;
            if (s == .max_writes and n == 0) return error.InvalidValue;
        },
        .priority_label, .workflow_label => if (value.len == 0 or
            std.mem.findAny(u8, value, " \t\n,") != null) return error.InvalidValue,
    }
    if (std.mem.eql(u8, value, s.default())) {
        return .{ .unset = .{ .section = "mirrors", .key = s.key() } };
    }
    return .{ .set = .{ .section = "mirrors", .key = s.key(), .value = value } };
}

/// `settingEdit`, and for the default mirror the `primary` line, its old
/// name, dropped.
pub fn settingEdits(
    arena: Allocator,
    cfg: RepoConfig,
    s: Setting,
    value: []const u8,
) (Allocator.Error || error{InvalidValue})![]const Edit {
    var out: std.ArrayList(Edit) = .empty;
    try out.append(arena, try settingEdit(cfg, s, value));
    if (s == .default_mirror and cfg.settings.legacy_primary)
        try out.append(arena, .{ .unset = .{ .section = "mirrors", .key = "primary" } });
    return out.items;
}

/// An `[issue]` setting `.gitissuez` may hold (git config overrides it).
pub const IssueSetting = enum {
    workflow_states,
    done_states,
    work_days,
    hours_per_day,

    pub fn key(s: IssueSetting) []const u8 {
        return switch (s) {
            .workflow_states => "workflowStates",
            .done_states => "doneStates",
            .work_days => "workDays",
            .hours_per_day => "hoursPerDay",
        };
    }

    /// As git config lists it: `issue.workflowstates`.
    pub fn configKey(s: IssueSetting) []const u8 {
        return switch (s) {
            .workflow_states => "issue.workflowstates",
            .done_states => "issue.donestates",
            .work_days => "issue.workdays",
            .hours_per_day => "issue.hoursperday",
        };
    }

    /// The value when unset; "" for every day.
    pub fn default(s: IssueSetting) []const u8 {
        return switch (s) {
            .workflow_states => "backlog,ready,in-progress,review",
            .done_states => "wontfix,duplicate",
            .work_days => "",
            .hours_per_day => "8",
        };
    }

    /// `.gitissuez`'s value; null when it has none.
    pub fn current(s: IssueSetting, cfg: RepoConfig) ?[]const u8 {
        var found: ?[]const u8 = null;
        for (cfg.issue) |e| if (std.mem.eql(u8, e.key, s.configKey())) {
            found = e.value;
        };
        return found;
    }
};

/// The `[issue]` setting as `value`: unset when empty or the default,
/// else set. InvalidValue: not one git issue takes there.
pub fn issueSettingEdit(
    arena: Allocator,
    s: IssueSetting,
    value_in: []const u8,
) (Allocator.Error || error{InvalidValue})!Edit {
    const value = std.mem.trim(u8, value_in, " \t");
    if (value.len == 0 or std.mem.eql(u8, value, s.default())) {
        return .{ .unset = .{ .section = "issue", .key = s.key() } };
    }
    const st = try settings_mod.fromConfig(arena, &.{.{ .key = s.configKey(), .value = value }});
    const refused = switch (s) {
        .workflow_states => st.invalid_workflow_state != null,
        .done_states => st.invalid_done_state != null,
        .work_days => st.invalid_work_days != null,
        .hours_per_day => st.invalid_hours_per_day != null,
    };
    if (refused) return error.InvalidValue;
    return .{ .set = .{ .section = "issue", .key = s.key(), .value = value } };
}

/// A `[patches]` setting.
pub const PatchSetting = enum {
    required_approvals,
    default_base,

    pub fn key(s: PatchSetting) []const u8 {
        return switch (s) {
            .required_approvals => "requiredApprovals",
            .default_base => "defaultBase",
        };
    }

    /// The value when unset; "" for the branch the remote's `HEAD` names.
    pub fn default(s: PatchSetting) []const u8 {
        return switch (s) {
            .required_approvals => "0",
            .default_base => "",
        };
    }

    /// Its value now, as text ("" for none).
    pub fn current(s: PatchSetting, arena: Allocator, p: Patches) Allocator.Error![]const u8 {
        return switch (s) {
            .required_approvals => std.fmt.allocPrint(
                arena,
                "{d}",
                .{p.required_approvals orelse 0},
            ),
            .default_base => p.default_base orelse "",
        };
    }
};

/// The `[patches]` setting as `value`: unset when empty or the default,
/// else set. InvalidValue: not one it takes.
pub fn patchSettingEdit(s: PatchSetting, value_in: []const u8) error{InvalidValue}!Edit {
    const value = std.mem.trim(u8, value_in, " \t");
    if (value.len == 0 or std.mem.eql(u8, value, s.default()))
        return .{ .unset = .{ .section = "patches", .key = s.key() } };
    const valid = switch (s) {
        .required_approvals => number(value) != null,
        .default_base => fields_fmt.isWritableRef(value),
    };
    if (!valid) return error.InvalidValue;
    return .{ .set = .{ .section = "patches", .key = s.key(), .value = value } };
}

/// A `[person]` for `name`, its section named after the first word
/// (lowercase, free).
pub fn addPerson(
    arena: Allocator,
    cfg: RepoConfig,
    name_in: []const u8,
) (Allocator.Error || error{InvalidValue})!struct { key: []const u8, edit: Edit } {
    const name = std.mem.trim(u8, name_in, " \t");
    if (name.len == 0 or std.mem.findScalar(u8, name, '\n') != null) return error.InvalidValue;
    var it = std.mem.tokenizeAny(u8, name, " \t");
    var base: std.ArrayList(u8) = .empty;
    for (it.next() orelse name) |c| {
        const lc = std.ascii.toLower(c);
        if (std.ascii.isAlphanumeric(lc) or lc == '-') try base.append(arena, lc);
    }
    if (base.items.len == 0) try base.appendSlice(arena, "person");
    var key_name: []const u8 = base.items;
    var n: u32 = 2;
    while (personNamed(cfg, key_name)) : (n += 1) {
        key_name = try std.fmt.allocPrint(arena, "{s}-{d}", .{ base.items, n });
    }
    return .{ .key = key_name, .edit = .{ .set = .{
        .section = "person",
        .subsection = key_name,
        .key = "name",
        .value = name,
    } } };
}

fn personNamed(cfg: RepoConfig, key_name: []const u8) bool {
    for (cfg.people) |p| if (std.mem.eql(u8, p.key, key_name)) return true;
    return false;
}

/// A person's `name` or `email`; empty unsets it.
pub fn personField(person: []const u8, field: enum { name, email }, value_in: []const u8) Edit {
    const value = std.mem.trim(u8, value_in, " \t");
    const k = @tagName(field);
    if (value.len == 0) {
        return .{ .unset = .{ .section = "person", .subsection = person, .key = k } };
    }
    return .{ .set = .{ .section = "person", .subsection = person, .key = k, .value = value } };
}

/// A person's logins on a mirror, in place of the ones there: the first
/// is the one written to, the others old accounts. Words, any separator.
pub fn personLogins(
    arena: Allocator,
    person: []const u8,
    mirror_name: []const u8,
    logins: []const u8,
) Allocator.Error![]const Edit {
    var out: std.ArrayList(Edit) = .empty;
    try out.append(arena, .{
        .unset = .{ .section = "person", .subsection = person, .key = mirror_name },
    });
    var it = std.mem.tokenizeAny(u8, logins, " \t,");
    while (it.next()) |l| try out.append(arena, .{ .add = .{
        .section = "person",
        .subsection = person,
        .key = mirror_name,
        .value = l,
    } });
    return out.items;
}

/// What a view is with nothing set, so what `.gitissuez` leaves out.
pub fn viewDefaults(kind: View.Kind) View.Shows {
    return switch (kind) {
        .list => .{ .list = .{ .sort = .updated } },
        .board => .{ .board = .{ .sort = .rank } },
        .timeline => .{ .timeline = .{ .sort = .start, .tree = true } },
        .milestones => .{ .milestones = .{} },
    };
}

/// A tab's digit: 1 to 4 are the default views'.
fn validViewKey(k: u8) bool {
    return k == '0' or (k >= '5' and k <= '9');
}

/// A view's name: one line of at most 32 bytes, not blank, no tab.
pub fn validViewName(name: []const u8) bool {
    if (name.len == 0 or name.len > 32) return false;
    if (std.mem.trim(u8, name, " \t").len == 0) return false;
    return std.mem.findAny(u8, name, "\r\n\t") == null;
}

/// `[view "<name>"]` as `v` has it, in place of what is there: `view`
/// always, `key` when set, the rest only where they differ from
/// `viewDefaults`. InvalidValue: a key other than `5`-`9` or `0`, a name
/// `validViewName` refuses, or a filter of several lines or with a
/// `Shows.filterProblem`.
pub fn viewEdits(arena: Allocator, v: View) (Allocator.Error || error{InvalidValue})![]const Edit {
    if (!validViewName(v.name)) return error.InvalidValue;
    if (v.key) |k| if (!validViewKey(k)) return error.InvalidValue;
    if (std.mem.findAny(u8, v.shows.filter(), "\r\n") != null) return error.InvalidValue;
    var why: [filter_mod.problem_max]u8 = undefined;
    if (v.shows.filterProblem(&why) != null) return error.InvalidValue;
    const Row = struct { []const u8, ?[]const u8 };
    const flag = struct {
        fn f(x: bool, default: bool) ?[]const u8 {
            return if (x == default) null else if (x) "true" else "false";
        }
    }.f;
    var rows: std.ArrayList(Row) = .empty;
    try rows.append(arena, .{ "view", @tagName(v.shows) });
    try rows.append(arena, .{ "key", if (v.key) |k| try arena.dupe(u8, &.{k}) else null });
    switch (viewDefaults(v.shows)) {
        inline else => |d, tag| {
            const x = @field(v.shows, @tagName(tag));
            try rows.appendSlice(arena, &.{
                .{ "filter", if (x.filter.len > 0) x.filter else null },
                .{ "scope", if (x.scope != d.scope) @tagName(x.scope) else null },
                .{ "sort", if (x.sort != d.sort) @tagName(x.sort) else null },
                .{ "reverse", flag(x.reverse, d.reverse) },
            });
        },
    }
    // Unset on milestones, which have none: from what it was before.
    const x = v.shows.issues();
    const then = if (x) |i| i.then else null;
    try rows.appendSlice(arena, &.{
        .{ "then", if (then) |t| @tagName(t) else null },
        .{ "thenReverse", if (then != null) flag(x.?.then_reverse, false) else null },
        .{ "tree", if (x) |i| flag(i.tree, viewDefaults(v.shows).issues().?.tree) else null },
    });
    var out: std.ArrayList(Edit) = .empty;
    for (rows.items) |r| try out.append(arena, if (r[1]) |value|
        .{ .set = .{ .section = "view", .subsection = v.name, .key = r[0], .value = value } }
    else
        .{ .unset = .{ .section = "view", .subsection = v.name, .key = r[0] } });
    return out.items;
}

pub fn removeView(name: []const u8) Edit {
    return .{ .remove_section = .{ .section = "view", .subsection = name } };
}

pub fn removePerson(person: []const u8) Edit {
    return .{ .remove_section = .{ .section = "person", .subsection = person } };
}

/// This clone trusts the mirror's URL as it is now (`git issue mirror
/// trust`): local git config `issue.mirror.<name>.trusted`.
pub fn trust(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    m: Mirror,
) (B.Error || Allocator.Error)![]const u8 {
    const key = try trustKey(arena, m.name);
    const value = try trustValue(arena, m);
    for (try backend.configGetAll(arena, key)) |o| try backend.configUnsetValue(key, o);
    try backend.configAdd(key, value);
    return value;
}

/// This clone no longer trusts the mirror named `name`.
pub fn untrust(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    name: []const u8,
) (B.Error || Allocator.Error)!void {
    const key = try trustKey(arena, name);
    for (try backend.configGetAll(arena, key)) |o| try backend.configUnsetValue(key, o);
}

/// Whether this clone trusts the mirror: local git config
/// `issue.mirror.<name>.trusted` is its URL.
pub fn trusted(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    m: Mirror,
) (B.Error || Allocator.Error)!bool {
    const key = try trustKey(arena, m.name);
    const v = (try backend.configGet(arena, key)) orelse return false;
    return std.mem.eql(u8, v, try trustValue(arena, m));
}

/// Whether a plain sync runs the mirrors too: this clone's git config
/// `issue.mirrorOnSync` (`true`, `yes`, `on`, `1`, or `false`, `no`,
/// `off`, `0`), by default only in CI (`ci`). Trusting a mirror only
/// allows its URL: outside CI a person's token runs none unasked.
pub fn mirrorOnSync(
    comptime B: type,
    arena: Allocator,
    backend: *B,
    ci: bool,
) (B.Error || Allocator.Error)!bool {
    const v = (try backend.configGet(arena, "issue.mirroronsync")) orelse return ci;
    const t = std.mem.trim(u8, v, " \t");
    for ([_][]const u8{ "false", "no", "off", "0" }) |off| {
        if (std.ascii.eqlIgnoreCase(t, off)) return false;
    }
    for ([_][]const u8{ "true", "yes", "on", "1" }) |on| {
        if (std.ascii.eqlIgnoreCase(t, on)) return true;
    }
    return ci;
}

pub fn trustKey(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "issue.mirror.{s}.trusted", .{name});
}

/// What trust is given to: the repository, canonical (`forge:host/
/// owner/repo`), so another spelling of the same `url` stays trusted.
pub fn trustValue(arena: Allocator, m: Mirror) Allocator.Error![]const u8 {
    const r = m.repository() catch return m.url;
    return r.canonical(arena);
}

const testing = std.testing;

test parse {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try parse(a,
        \\[mirrors]
        \\    remote = origin
        \\    deletions = hub
        \\    maxDeletes = 3
        \\    primary = codeberg
        \\[mirror "github"]
        \\    url = github:acme/app
        \\    primary = true
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
        \\[person "ada"]
        \\    name = Ada Lovelace
        \\    email = ada@acme.org
        \\    github = ada
        \\    codeberg = ada-l
        \\[issue]
        \\    workflowStates = backlog,doing
        \\    remote = evil
        \\[view "bugs"]
        \\    key = 5
        \\    view = board
        \\    filter = label:bug
        \\[core]
        \\    sshCommand = rm -rf /
    );
    try testing.expectEqual(@as(usize, 2), c.mirrors.len);
    // `primary` is the old name of `default`.
    try testing.expectEqualStrings("codeberg", c.defaultMirror().?.name);
    try testing.expect(c.settings.legacy_primary);
    try testing.expectEqual(Deletions.hub, c.settings.deletions);
    try testing.expectEqual(@as(u32, 3), c.settings.max_deletes);
    const ada = c.personOn("codeberg", "ADA-L").?;
    try testing.expectEqualStrings("ada@acme.org", ada.email.?);
    try testing.expectEqualStrings("ada", ada.loginOn("github").?);
    try testing.expectEqualStrings("Ada Lovelace", c.personByEmail("ada@acme.org").?.name.?);
    try testing.expectEqual(@as(usize, 1), c.issue.len);
    try testing.expectEqualStrings("issue.workflowstates", c.issue[0].key);
    try testing.expectEqual(@as(?u8, '5'), c.views[0].key);
    try testing.expectEqualStrings("label:bug", c.views[0].shows.board.filter);
    // mirrors.remote, mirror.primary, issue.remote and core.* are refused.
    try testing.expectEqual(@as(usize, 4), c.problems.len);
    const want = "unknown key mirrors.remote";
    try testing.expectEqualStrings(want, c.problems[0].message);
    try testing.expect(!c.mirrors[0].is_default);
}

test "parse: a login under two people is a problem" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try parse(a,
        \\[person "ada"]
        \\    github = ada
        \\    github = ada-old
        \\[person "bob"]
        \\    github = ADA
    );
    try testing.expectEqual(@as(usize, 1), c.problems.len);
    try testing.expectEqual(@as(u32, 5), c.problems[0].line);
    const want = "ADA on github is [person \"ada\"]'s already";
    try testing.expectEqualStrings(want, c.problems[0].message);
    try testing.expectEqualStrings("ada", c.personOn("github", "ada-old").?.key);
}

test "parse: a login on a mirror whose name has capitals" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try parse(a,
        \\[mirror "GitHub"]
        \\    url = github:acme/app
        \\[person "ada"]
        \\    GitHub = ada-gh
    );
    try testing.expectEqual(@as(usize, 0), c.problems.len);
    try testing.expectEqualStrings("ada", c.personOn("GitHub", "ada-gh").?.key);
    try testing.expectEqualStrings("ada-gh", c.people[0].loginOn("GitHub").?);
}

test "parse: [mirrors] default and commitNumbers name a mirror" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // The only mirror is the default without one.
    const one = try parse(a,
        \\[mirror "github"]
        \\    url = github:acme/app
    );
    try testing.expectEqualStrings("github", one.defaultMirror().?.name);
    try testing.expectEqualStrings("github", one.commitNumbersMirror().?.name);
    const two = try parse(a,
        \\[mirror "github"]
        \\    url = github:acme/app
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
    );
    try testing.expect(two.defaultMirror() == null);
    const typo = try parse(a,
        \\[mirrors]
        \\    default = githbu
        \\    commitNumbers = nope
        \\[mirror "github"]
        \\    url = github:acme/app
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
    );
    try testing.expect(typo.defaultMirror() == null);
    try testing.expectEqual(@as(usize, 2), typo.problems.len);
    try testing.expectEqual(@as(u32, 2), typo.problems[0].line);
    try testing.expectEqualStrings(
        "mirrors.default is the name of a [mirror]",
        typo.problems[0].message,
    );
    // By alias too; `default` wins over `primary`, its old name.
    const both = try parse(a,
        \\[mirrors]
        \\    primary = github
        \\    default = CB
        \\    commitNumbers = gh
        \\[mirror "github"]
        \\    url = github:acme/app
        \\    alias = gh
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
        \\    alias = cb
    );
    try testing.expectEqual(@as(usize, 0), both.problems.len);
    try testing.expectEqualStrings("codeberg", both.defaultMirror().?.name);
    try testing.expectEqualStrings("codeberg", both.settings.default.?);
    try testing.expectEqualStrings("github", both.settings.commit_numbers.?);
    try testing.expectEqualStrings("github", both.commitNumbersMirror().?.name);
    try testing.expect(both.settings.legacy_primary);
}

test "parse: [mirror] alias" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try parse(a,
        \\[mirror "github"]
        \\    url = github:acme/app
        \\    alias = gh
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
        \\    alias = GH
        \\[mirror "gitea"]
        \\    url = gitea:acme/app
        \\    alias = github
        \\[mirror "west"]
        \\    url = forgejo:git.example.com/acme/app
        \\    alias = 9west
    );
    try testing.expectEqualStrings("gh", c.mirrors[0].label());
    try testing.expectEqualStrings("github", c.byNameOrAlias("Gh").?.name);
    try testing.expectEqualStrings("gitea", c.byNameOrAlias("gitea").?.name);
    try testing.expect(c.byNameOrAlias("nope") == null);
    // Another's alias or name, and a bad one: dropped, reported.
    try testing.expect(c.mirrors[1].alias == null);
    try testing.expectEqualStrings("codeberg", c.mirrors[1].label());
    try testing.expect(c.mirrors[2].alias == null);
    try testing.expect(c.mirrors[3].alias == null);
    try testing.expectEqual(@as(usize, 3), c.problems.len);
    try testing.expect(aliasFree(c, "codeberg", "cb"));
    try testing.expect(!aliasFree(c, "codeberg", "GH"));
    try testing.expect(!aliasFree(c, "codeberg", "gitea"));
    try testing.expect(aliasFree(c, "github", "gh"));
    try testing.expect(!aliasFree(c, "github", "-x"));
}

test "parse: mirror names differing only in case: the later is ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const c = try parse(a,
        \\[mirror "GitHub"]
        \\    url = github:acme/app
        \\[mirror "github"]
        \\    url = github:acme/other
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
    );
    try testing.expectEqual(@as(usize, 2), c.mirrors.len);
    try testing.expectEqualStrings("github:acme/app", c.byNameOrAlias("github").?.url);
    try testing.expectEqual(@as(usize, 1), c.problems.len);
    try testing.expect(std.mem.find(u8, c.problems[0].message, "names ignore case") != null);
    // A name proposed for a new one is free of them too.
    try testing.expectEqualStrings("github-2", try freeName(a, c, "GITHUB"));
}

test "parse: a mirror name that isn't a plain word is ignored" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    // Shell completion offers the names: one from a cloned repository
    // mustn't run anything there.
    const c = try parse(a,
        \\[mirrors]
        \\    default = x$(touch${IFS}pwned)
        \\[mirror "x$(touch${IFS}pwned)"]
        \\    url = github:acme/app
        \\[mirror "a b"]
        \\    url = github:acme/other
        \\[mirror "-x"]
        \\    url = github:acme/third
        \\[mirror "codeberg"]
        \\    url = forgejo:acme/app
        \\[mirror "my_forge"]
        \\    url = forgejo:acme/more
        \\[mirror "codeberg.org"]
        \\    url = forgejo:acme/last
    );
    // What 0.9 took by hand stays.
    try testing.expectEqual(@as(usize, 3), c.mirrors.len);
    try testing.expectEqualStrings("codeberg", c.mirrors[0].name);
    try testing.expectEqualStrings("my_forge", c.mirrors[1].name);
    try testing.expectEqualStrings("codeberg.org", c.mirrors[2].name);
    try testing.expect(c.settings.default == null);
    // The three names, then the default that names none.
    try testing.expectEqual(@as(usize, 4), c.problems.len);
    try testing.expect(std.mem.find(u8, c.problems[0].message, "is ignored") != null);
}

test "aliasEdits: settings naming the old alias follow it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "[mirrors]\n\tdefault = GH\n\tcommitNumbers = gh\n" ++
        "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
        "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n";
    const cfg = try parse(a, text);
    const renamed = try gitconfig.edit(a, text, try aliasEdits(a, cfg, "github", "hub"));
    const r = try parse(a, renamed);
    try testing.expectEqual(@as(usize, 0), r.problems.len);
    try testing.expectEqualStrings("hub", r.settings.default_written.?);
    try testing.expectEqualStrings("hub", r.settings.commit_numbers_written.?);
    try testing.expectEqualStrings("github", r.defaultMirror().?.name);
    // Removed: by its name.
    const removed = try gitconfig.edit(a, renamed, try aliasEdits(a, r, "github", ""));
    const n = try parse(a, removed);
    try testing.expectEqual(@as(usize, 0), n.problems.len);
    try testing.expectEqualStrings("github", n.settings.default_written.?);
    try testing.expectEqualStrings("github", n.settings.commit_numbers_written.?);
    // Settings by name, or naming another mirror, stay as they are.
    const by_name = "[mirrors]\n\tdefault = codeberg\n\tcommitNumbers = github\n" ++
        "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
        "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n";
    const kept = try aliasEdits(a, try parse(a, by_name), "github", "hub");
    try testing.expectEqual(@as(usize, 1), kept.len);
    // An old `primary` naming the alias: `default` now.
    const legacy = "[mirrors]\n\tprimary = gh\n" ++
        "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
        "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n";
    const l = try parse(a, try gitconfig.edit(
        a,
        legacy,
        try aliasEdits(a, try parse(a, legacy), "github", ""),
    ));
    try testing.expectEqualStrings("github", l.defaultMirror().?.name);
    try testing.expect(!l.settings.legacy_primary);
}

test "addMirrorEdits: the second mirror makes the first the default" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const none: RepoConfig = .{};
    const first = try addMirrorEdits(a, none, "github", "github:acme/app", "gh", false);
    const text = try gitconfig.edit(a, "", first);
    try testing.expectEqualStrings(
        "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n",
        text,
    );
    const second = try addMirrorEdits(a, try parse(a, text), "cb", "forgejo:acme/app", null, false);
    const both = try parse(a, try gitconfig.edit(a, text, second));
    try testing.expectEqualStrings("github", both.defaultMirror().?.name);
    // Removing one of two: the one left needs no default.
    const removed = try gitconfig.edit(a, try gitconfig.edit(a, text, second), try removeMirror(
        a,
        both,
        "cb",
    ));
    try testing.expect(std.mem.find(u8, removed, "default") == null);
    // An old `primary` goes when `default` is written.
    const old = try parse(a, "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n" ++
        "\turl = github:acme/app\n[mirror \"cb\"]\n\turl = forgejo:acme/app\n");
    const edits = try settingEdits(a, old, .default_mirror, "cb");
    const now = try parse(a, try gitconfig.edit(
        a,
        "[mirrors]\n\tprimary = github\n[mirror \"github\"]\n" ++
            "\turl = github:acme/app\n[mirror \"cb\"]\n\turl = forgejo:acme/app\n",
        edits,
    ));
    try testing.expectEqualStrings("cb", now.defaultMirror().?.name);
    try testing.expect(!now.settings.legacy_primary);
}

test "editFile: the work tree's .gitissuez, edited in place; trust and untrust" {
    const TestRepo = @import("test_repo.zig").TestRepo;
    const GitSim = @import("../backend/GitSim.zig");
    var fx: TestRepo = .{};
    defer fx.deinit();
    const a, const sim, _ = try fx.open(41);
    try editFile(GitSim, a, sim, &.{
        .{ .set = .{
            .section = "mirror",
            .subsection = "codeberg",
            .key = "url",
            .value = "forgejo:acme/app",
        } },
        .{ .set = .{ .section = "mirrors", .key = "default", .value = "codeberg" } },
    });
    const cfg = (try load(GitSim, a, sim)).?;
    try testing.expectEqual(@as(usize, 1), cfg.mirrors.len);
    try testing.expectEqualStrings("codeberg", cfg.defaultMirror().?.name);
    try testing.expect(!try trusted(GitSim, a, sim, cfg.mirrors[0]));
    _ = try trust(GitSim, a, sim, cfg.mirrors[0]);
    try testing.expect(try trusted(GitSim, a, sim, cfg.mirrors[0]));
    try untrust(GitSim, a, sim, "codeberg");
    try testing.expect(!try trusted(GitSim, a, sim, cfg.mirrors[0]));
}

test "mirrorOnSync: off outside CI, on in CI, unless issue.mirrorOnSync says" {
    const TestRepo = @import("test_repo.zig").TestRepo;
    const GitSim = @import("../backend/GitSim.zig");
    var fx: TestRepo = .{};
    defer fx.deinit();
    const a, const sim, _ = try fx.open(42);
    try testing.expect(!try mirrorOnSync(GitSim, a, sim, false));
    try testing.expect(try mirrorOnSync(GitSim, a, sim, true));
    for ([_][]const u8{ "true", "Yes", "on", "1" }) |v| {
        try sim.configAdd("issue.mirroronsync", v);
        try testing.expect(try mirrorOnSync(GitSim, a, sim, false));
        try sim.configUnsetValue("issue.mirroronsync", v);
    }
    for ([_][]const u8{ "false", "NO", "off", "0" }) |v| {
        try sim.configAdd("issue.mirroronsync", v);
        try testing.expect(!try mirrorOnSync(GitSim, a, sim, true));
        try sim.configUnsetValue("issue.mirroronsync", v);
    }
    // A value it doesn't know: the default.
    try sim.configAdd("issue.mirroronsync", "sometimes");
    try testing.expect(!try mirrorOnSync(GitSim, a, sim, false));
    try testing.expect(try mirrorOnSync(GitSim, a, sim, true));
}

test "proposeMirror: URLs of every kind, a free name, which forge for an unknown host" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cfg = try parse(a, "[mirror \"github\"]\n\turl = github:acme/app\n");
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "https://codeberg.org/acme/app", "codeberg", "forgejo:acme/app" },
        .{ "git@codeberg.org:acme/app.git", "codeberg", "forgejo:acme/app" },
        .{ "ssh://git@codeberg.org:2222/acme/app.git", "codeberg", "forgejo:acme/app" },
        .{ "https://codeberg.org/acme/app/issues/3", "codeberg", "forgejo:acme/app" },
        .{ "https://github.com/acme/other", "github-2", "github:acme/other" },
        .{ "https://gitea.com/acme/app.git", "gitea", "gitea:acme/app" },
        .{ "forgejo:git.example.com/acme/app", "example", "forgejo:git.example.com/acme/app" },
    };
    for (cases) |c| {
        const p = try proposeMirror(a, cfg, c[0], null);
        try testing.expectEqualStrings(c[1], p.mirror.name);
        try testing.expectEqualStrings(c[2], p.mirror.url);
    }
    const other = try proposeMirror(a, cfg, "https://git.example.com:3000/sub/acme/app", null);
    try testing.expectEqualStrings("git.example.com:3000/sub", other.which_forge);
    const known = try proposeMirror(a, cfg, "https://git.example.com:3000/sub/acme/app", .forgejo);
    try testing.expectEqualStrings("forgejo:git.example.com:3000/sub/acme/app", known.mirror.url);
    try testing.expectEqualStrings("example", known.mirror.name);
    const again = try proposeMirror(a, cfg, "https://GitHub.com/acme/app", null);
    try testing.expectEqualStrings("github", again.already);
    try testing.expectError(error.InvalidUrl, proposeMirror(a, cfg, "not a url", null));
    const owner_only = proposeMirror(a, cfg, "https://github.com/acme", null);
    try testing.expectError(error.InvalidUrl, owner_only);
    try testing.expect(validMirrorName("codeberg-2"));
    try testing.expect(!validMirrorName("2nd") and !validMirrorName("a_b"));
    try testing.expect(!validMirrorName(""));
}

test "removeMirror and settingEdit: what names it goes; defaults unset" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "[mirrors]\n\tprimary = codeberg\n\tmaxWrites = 100\n" ++
        "[mirror \"github\"]\n\turl = github:acme/app\n" ++
        "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n" ++
        "[person \"ada\"]\n\tname = Ada\n\tgithub = ada\n\tcodeberg = ada-l\n";
    const cfg = try parse(a, text);
    const out = try gitconfig.edit(a, text, try removeMirror(a, cfg, "codeberg"));
    try testing.expectEqualStrings("[mirrors]\n\tmaxWrites = 100\n" ++
        "[mirror \"github\"]\n\turl = github:acme/app\n" ++
        "[person \"ada\"]\n\tname = Ada\n\tgithub = ada\n", out);
    const back = try settingEdit(cfg, .max_writes, "500");
    try testing.expectEqualStrings("maxWrites", back.unset.key);
    try testing.expectEqualStrings("hub", (try settingEdit(cfg, .deletions, "hub")).set.value);
    try testing.expectError(error.InvalidValue, settingEdit(cfg, .deletions, "both"));
    try testing.expectError(error.InvalidValue, settingEdit(cfg, .max_writes, "0"));
    try testing.expectError(error.InvalidValue, settingEdit(cfg, .default_mirror, "gitlab"));
    try testing.expect(try settingEdit(cfg, .default_mirror, "") == .unset);
    try testing.expectEqualStrings("100", try Setting.max_writes.current(a, cfg.settings));
}

test "issueSettingEdit, people: defaults unset, bad values refused, sections named" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "[issue]\n\thoursPerDay = 6\n[person \"ada\"]\n\tname = Ada\n";
    const cfg = try parse(a, text);
    try testing.expectEqualStrings("6", IssueSetting.hours_per_day.current(cfg).?);
    try testing.expect(IssueSetting.work_days.current(cfg) == null);
    try testing.expect(try issueSettingEdit(a, .hours_per_day, "8") == .unset);
    try testing.expect(try issueSettingEdit(a, .hours_per_day, "") == .unset);
    try testing.expectEqualStrings("7", (try issueSettingEdit(a, .hours_per_day, "7")).set.value);
    try testing.expectError(error.InvalidValue, issueSettingEdit(a, .hours_per_day, "25"));
    try testing.expectError(error.InvalidValue, issueSettingEdit(a, .work_days, "monday-ish"));
    try testing.expectError(error.InvalidValue, issueSettingEdit(a, .workflow_states, "To Do"));
    _ = try issueSettingEdit(a, .work_days, "mon,tue,wed,thu,fri");
    const p = try addPerson(a, cfg, "Ada Byron");
    try testing.expectEqualStrings("ada-2", p.key);
    var out = try gitconfig.edit(a, text, &.{p.edit});
    out = try gitconfig.edit(a, out, try personLogins(a, "ada-2", "github", "ada ada-old"));
    out = try gitconfig.edit(a, out, &.{personField("ada-2", .email, "ada@acme.org")});
    const back = try parse(a, out);
    try testing.expectEqual(@as(usize, 2), back.people.len);
    try testing.expectEqualStrings("ada", back.people[1].loginOn("github").?);
    try testing.expectEqual(@as(usize, 2), back.people[1].logins.len);
    try testing.expectEqualStrings("ada@acme.org", back.people[1].email.?);
    out = try gitconfig.edit(a, out, &.{removePerson("ada-2")});
    try testing.expectEqual(@as(usize, 1), (try parse(a, out)).people.len);
}

test "[patches]: approvals and the base, checked when read and written" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none = try parse(arena, "[issue]\n\thoursPerDay = 6\n");
    try testing.expectEqual(@as(u32, 0), none.patches.rules().required_approvals);
    try testing.expect(none.patches.default_base == null);
    const c = try parse(arena, "[patches]\n\trequiredApprovals = 2\n\tdefaultBase = dev\n");
    try testing.expectEqual(@as(usize, 0), c.problems.len);
    try testing.expectEqual(@as(u32, 2), c.patches.rules().required_approvals);
    try testing.expectEqualStrings("dev", c.patches.default_base.?);
    const wrong = try parse(arena, "[patches]\n\trequiredApprovals = two\n" ++
        "\tdefaultBase = a..b\n\tci = yes\n");
    try testing.expectEqual(@as(usize, 3), wrong.problems.len);
    try testing.expect(wrong.patches.required_approvals == null);
    try testing.expect(wrong.patches.default_base == null);

    const set = try patchSettingEdit(.required_approvals, " 1 ");
    try testing.expectEqualStrings("1", set.set.value);
    try testing.expectEqualStrings("requiredApprovals", set.set.key);
    try testing.expect(try patchSettingEdit(.required_approvals, "0") == .unset);
    try testing.expect(try patchSettingEdit(.default_base, "") == .unset);
    try testing.expectError(error.InvalidValue, patchSettingEdit(.required_approvals, "-1"));
    try testing.expectError(error.InvalidValue, patchSettingEdit(.default_base, "a b"));
    try testing.expectEqualStrings(
        "2",
        try PatchSetting.current(.required_approvals, arena, c.patches),
    );
}

test "parseAddress: a web URL, forge:host/owner/repo, an unknown host" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const web = (try parseAddress(a, " https://codeberg.org/acme/app/issues/3 ", null)).repository;
    try testing.expectEqual(ic.Forge.forgejo, web.forge);
    try testing.expectEqualStrings("codeberg.org", web.host);
    try testing.expectEqualStrings("acme", web.owner);
    try testing.expectEqualStrings("app", web.name);
    const hosted = (try parseAddress(a, "gitea:git.example.com/acme/app", null)).repository;
    try testing.expectEqualStrings("git.example.com", hosted.host);
    const plain = (try parseAddress(a, "github:acme/app", null)).repository;
    try testing.expectEqualStrings("github.com", plain.host);
    const which = try parseAddress(a, "https://git.example.com/acme/app", null);
    try testing.expectEqualStrings("git.example.com", which.which_forge.host);
    const given = try parseAddress(a, "https://git.example.com/acme/app", .gitea);
    try testing.expectEqual(ic.Forge.gitea, given.repository.forge);
    try testing.expectError(error.InvalidUrl, parseAddress(a, "gitlab:acme/app", null));
}

test "viewEdits: what differs from the view's defaults, in place of what was there" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "# shared views\n[view \"Bugs\"]\n\tview = list\n\tfilter = old\n\ttree = true\n";
    // A board, sorted as boards are: only view, key and filter written.
    const board: View = .{
        .name = "Bugs",
        .key = '5',
        .shows = .{ .board = .{ .filter = "label:bug", .sort = .rank } },
    };
    const out = try gitconfig.edit(a, text, try viewEdits(a, board));
    try testing.expect(std.mem.startsWith(u8, out, "# shared views\n"));
    const c = try parse(a, out);
    try testing.expectEqual(@as(usize, 0), c.problems.len);
    try testing.expectEqual(@as(usize, 1), c.views.len);
    const v = c.views[0];
    try testing.expectEqual(@as(?u8, '5'), v.key);
    try testing.expect(v.shows.eql(board.shows));
    try testing.expect(std.mem.indexOf(u8, out, "sort") == null);
    // Another sort and a reverse are written; removing it drops the section.
    const sorted = try gitconfig.edit(a, out, try viewEdits(a, .{
        .name = "Bugs",
        .shows = .{ .board = .{ .sort = .due, .reverse = true } },
    }));
    const s = (try parse(a, sorted)).views[0];
    try testing.expectEqual(filter_mod.SortKey.due, s.shows.board.sort);
    try testing.expect(s.shows.board.reverse and s.key == null);
    // Milestones instead: what only issues have goes.
    const then = try gitconfig.edit(a, sorted, try viewEdits(a, .{
        .name = "Bugs",
        .shows = .{ .timeline = .{ .sort = .due, .then = .rank, .then_reverse = true } },
    }));
    try testing.expect(std.mem.find(u8, then, "tree = false") != null);
    const ms = try gitconfig.edit(a, then, try viewEdits(a, .{
        .name = "Bugs",
        .shows = .{ .milestones = .{ .scope = .all, .sort = .health } },
    }));
    try testing.expectEqualStrings("# shared views\n[view \"Bugs\"]\n\tview = milestones\n" ++
        "\tsort = health\n\tscope = all\n", ms);
    const gone = try parse(a, try gitconfig.edit(a, sorted, &.{removeView("Bugs")}));
    try testing.expectEqual(@as(usize, 0), gone.views.len);
    for ([_]View{
        .{ .name = "x", .key = '3', .shows = viewDefaults(.list) },
        .{ .name = "", .shows = viewDefaults(.list) },
        .{ .name = "x", .shows = .{ .milestones = .{ .filter = "a\nb" } } },
        .{ .name = "x", .shows = .{ .list = .{ .filter = "is:overdue", .sort = .due } } },
        .{ .name = "x", .shows = .{ .milestones = .{ .filter = "is:child" } } },
    }) |bad_view| try testing.expectError(error.InvalidValue, viewEdits(a, bad_view));
}

test "parse: a view's bad values are problems, the view's defaults in their place" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const c = try parse(arena_state.allocator(),
        \\[view "x"]
        \\  scope = completed
        \\  key = 3
        \\  sort = priorty
        \\  then = nope
        \\  thenReverse = true
        \\  reverse = maybe
        \\  tree
        \\  filter = label:bug
        \\[view "gantt"]
        \\  view = gantt
        \\  scope = opne
        \\[view "ms"]
        \\  scope = completed
        \\  tree = true
        \\  reverse = off
        \\  view = milestones
        \\[view "abcdefghijklmnopqrstuvwxyz0123456"]
        \\  view = list
        \\[view "late"]
        \\  filter = is:overdue p:high
        \\
    );
    try testing.expectEqual(@as(usize, 3), c.views.len);
    try testing.expectEqualStrings("is:overdue p:high", c.views[2].shows.list.filter);
    try testing.expectEqualStrings("x", c.views[0].name);
    try testing.expectEqual(@as(?u8, null), c.views[0].key);
    const x: View.Shows = .{ .list = .{ .filter = "label:bug", .sort = .updated, .tree = true } };
    try testing.expect(c.views[0].shows.eql(x));
    // `view` last in the section: the keys before it are its own all the same.
    const ms: View.Shows = .{ .milestones = .{ .scope = .completed } };
    try testing.expect(c.views[1].shows.eql(ms));
    const want = [_]struct { u32, []const u8 }{
        .{ 2, "view.scope is one of open, done, all" },
        .{ 3, "view.key is 5 to 9 or 0" },
        .{ 4, "view.sort is one of updated, created, priority, title, state, due, start, " ++
            "id, rank" },
        .{ 5, "view.then is one of updated, created, priority, title, state, due, start, " ++
            "id, rank" },
        .{ 7, "view.reverse is true or false" },
        .{ 11, "view.view is list, board, milestones or timeline" },
        .{ 15, "view.tree is not for a milestones view" },
        .{ 19, "a view's name is one line of at most 32 bytes" },
        .{ 21, "view.filter is wrong: unknown is:overdue, try blocked, child, root, parent, " ++
            "unassigned, conflict, problem, unpushed, quarantined, patch, draft, merged, " ++
            "open, done, closed" },
    };
    try testing.expectEqual(want.len, c.problems.len);
    for (want, c.problems) |w, p| {
        try testing.expectEqual(w[0], p.line);
        try testing.expectEqualStrings(w[1], p.message);
    }
}

test "urlEdit, checkNewMirror, issueSettings" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const text = "[issue]\n\tworkflowStates = todo,doing\n\thoursPerDay = 6\n" ++
        "[mirror \"github\"]\n\turl = github:acme/app\n\talias = gh\n" ++
        "[mirror \"codeberg\"]\n\turl = forgejo:acme/app\n";
    const cfg = try parse(a, text);
    const moved = (try urlEdit(a, cfg, "github", "https://github.com/acme/other")).?;
    const c = try parse(a, try gitconfig.edit(a, text, &.{moved}));
    try testing.expectEqualStrings("github:acme/other", c.mirror("github").?.url);
    try testing.expect(try urlEdit(a, cfg, "github", "github:acme/app") == null);
    try testing.expectError(error.RepositoryTaken, urlEdit(a, cfg, "github", "forgejo:acme/app"));
    try testing.expectError(error.MirrorNotFound, urlEdit(a, cfg, "nope", "github:a/b"));
    try testing.expectError(error.InvalidUrl, urlEdit(a, cfg, "github", "not a url"));
    try testing.expectError(
        error.UnknownInstance,
        urlEdit(a, cfg, "github", "https://example.com/a/b"),
    );

    try checkNewMirror(cfg, "gitea", "gt");
    try testing.expectError(error.InvalidName, checkNewMirror(cfg, "1x", null));
    try testing.expectError(error.InvalidAlias, checkNewMirror(cfg, "gitea", "gh"));
    try testing.expectError(error.InvalidAlias, checkNewMirror(cfg, "gitea", "gitea"));
    try testing.expectError(error.NameTaken, checkNewMirror(cfg, "GH", null));

    const st = try cfg.issueSettings(a);
    try testing.expectEqual(@as(usize, 2), st.workflow_states.len);
    try testing.expectEqual(@as(u8, 6), st.hours_per_day);
}
