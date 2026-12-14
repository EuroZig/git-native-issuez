//! `.gitissuez` through the C API: read as a handle, edited with the
//! library's helpers (`issuez.repo_config`), which check what they write.

const std = @import("std");
const api = @import("api.zig");
const rt = @import("rt.zig");
const repo_mod = @import("repo.zig");
const issuez = @import("issuez");

const Allocator = std.mem.Allocator;
const Code = api.Code;
const Str = api.Str;
const Call = repo_mod.Call;
const Backend = repo_mod.Backend;
const rc = issuez.repo_config;
const Err = ?*?*api.Error;
const Out = ?*?*api.RepoConfig;

const PersonObj = struct {
    public: api.ConfigPerson,
    logins: []const api.ConfigLogin,
};

pub const RepoConfigObj = struct {
    arena: *std.heap.ArenaAllocator = undefined,
    mirrors: []const api.ConfigMirror,
    settings: api.ConfigSettings,
    /// By `api.IssueSetting`, as written; {NULL,0} unset.
    issue: [5]Str,
    people: []const PersonObj,
    views: []const api.ConfigView,
    problems: []const api.ConfigProblem,
};

fn build(a: Allocator, cfg: rc.RepoConfig) !RepoConfigObj {
    const d = cfg.defaultMirror();
    const mirrors = try a.alloc(api.ConfigMirror, cfg.mirrors.len);
    for (cfg.mirrors, mirrors) |m, *o| o.* = .{
        .name = try rt.dupeZ(a, m.name),
        .url = try rt.dupeZ(a, m.url),
        .alias = try rt.optZ(a, m.alias),
        .is_default = if (d) |x| std.mem.eql(u8, x.name, m.name) else false,
    };
    const st = cfg.settings;
    var issue: [5]Str = @splat(.{});
    for (std.enums.values(rc.IssueSetting)) |k| {
        issue[@backingInt(toApi(k))] = try rt.optZ(a, k.current(cfg));
    }
    const people = try a.alloc(PersonObj, cfg.people.len);
    for (cfg.people, people) |p, *o| {
        const logins = try a.alloc(api.ConfigLogin, p.logins.len);
        for (p.logins, logins) |l, *lo| lo.* = .{
            .mirror = try rt.dupeZ(a, l.mirror),
            .login = try rt.dupeZ(a, l.login),
        };
        o.* = .{ .public = .{
            .key = try rt.dupeZ(a, p.key),
            .name = try rt.optZ(a, p.name),
            .email = try rt.optZ(a, p.email),
            .login_count = logins.len,
        }, .logins = logins };
    }
    const views = try a.alloc(api.ConfigView, cfg.views.len);
    for (cfg.views, views) |v, *o| o.* = .{
        .name = try rt.dupeZ(a, v.name),
        .key = v.key orelse 0,
        .view = try rt.dupeZ(a, v.view),
        .filter = try rt.dupeZ(a, v.filter),
        .scope = try rt.dupeZ(a, v.scope),
        .sort = try rt.dupeZ(a, v.sort),
        .reverse = v.reverse,
        .then = try rt.dupeZ(a, v.then),
        .then_reverse = v.then_reverse,
        .tree = v.tree,
    };
    const problems = try a.alloc(api.ConfigProblem, cfg.problems.len);
    for (cfg.problems, problems) |p, *o| o.* = .{
        .line = p.line,
        .message = try rt.dupeZ(a, p.message),
    };
    return .{
        .mirrors = mirrors,
        .settings = .{
            .default_mirror = try rt.optZ(a, st.default),
            .commit_numbers = try rt.optZ(a, st.commit_numbers),
            .deletions = try rt.dupeZ(a, @tagName(st.deletions)),
            .max_deletes = st.max_deletes,
            .max_writes = st.max_writes,
            .priority_label = try rt.dupeZ(a, st.priority_label),
            .workflow_label = try rt.dupeZ(a, st.workflow_label),
        },
        .issue = issue,
        .people = people,
        .views = views,
        .problems = problems,
    };
}

fn toApi(k: rc.IssueSetting) api.IssueSetting {
    return switch (k) {
        .workflow_states => .workflow_states,
        .done_states => .done_states,
        .work_days => .work_days,
        .hours_per_day => .hours_per_day,
    };
}

fn loadIn(c: *Call) !rc.RepoConfig {
    return (try rc.load(Backend, c.arena(), &c.session.backend)) orelse .{};
}

/// The config as it is now, to `out` when wanted.
fn giveConfig(c: *Call, out: Out, err: Err) Code {
    const o = out orelse return .ok;
    const cfg = loadIn(c) catch |e| return c.fail(err, e);
    return rt.give(o, rt.owned(RepoConfigObj, build, .{cfg}), err);
}

pub fn issuez_repo_config_load(
    repo: ?*api.Repo,
    cancel: ?*api.Cancel,
    out: Out,
    err: Err,
) callconv(.c) Code {
    const o = out orelse return rt.badArgument(err, "out is NULL");
    var c = Call.begin(repo, cancel) catch |e| return rt.failError(err, e, .{});
    defer c.end();
    return giveConfig(&c, o, err);
}

const Reads = rt.Reads(api.RepoConfig, RepoConfigObj);
pub const issuez_repo_config_free = Reads.free();
pub const issuez_repo_config_mirror_count = Reads.count("mirrors");
pub const issuez_repo_config_mirror_at = Reads.refAt("mirrors");
pub const issuez_repo_config_settings = Reads.ref("settings");
pub const issuez_repo_config_person_count = Reads.count("people");
pub const issuez_repo_config_person_at = Reads.publicAt("people");
pub const issuez_repo_config_view_count = Reads.count("views");
pub const issuez_repo_config_view_at = Reads.refAt("views");
pub const issuez_repo_config_problem_count = Reads.count("problems");
pub const issuez_repo_config_problem_at = Reads.refAt("problems");

pub fn issuez_repo_config_issue_setting(
    cfg: ?*const api.RepoConfig,
    setting: u32,
) callconv(.c) Str {
    const o = rt.obj(RepoConfigObj, cfg) orelse return .{};
    return if (setting >= 1 and setting < o.issue.len) o.issue[setting] else .{};
}

pub fn issuez_repo_config_login_at(
    cfg: ?*const api.RepoConfig,
    person_index: usize,
    k: usize,
) callconv(.c) ?*const api.ConfigLogin {
    const o = rt.obj(RepoConfigObj, cfg) orelse return null;
    if (person_index >= o.people.len) return null;
    const logins = o.people[person_index].logins;
    return if (k < logins.len) &logins[k] else null;
}

// ─── Writes ────────────────────────────────────────────────────────────

/// What a write computes from the config as it is: its edits, or a
/// failure already reported.
const Plan = union(enum) { edits: []const rc.Edit, failed: Code };

fn invalid(err: Err, comptime message: []const u8) Plan {
    return .{ .failed = rt.fail(err, .e_invalid_value, message, .{}) };
}

/// Begins a call, plans its edits from the config, writes them, gives the
/// config as written.
fn write(
    repo: ?*api.Repo,
    out: Out,
    err: Err,
    comptime plan: anytype,
    args: anytype,
) Code {
    var c = Call.begin(repo, null) catch |e| return rt.failError(err, e, .{});
    defer c.end();
    const cfg = loadIn(&c) catch |e| return c.fail(err, e);
    const p = @call(.auto, plan, .{ c.arena(), cfg, err } ++ args) catch return rt.oom(err);
    const edits = switch (p) {
        .edits => |e| e,
        .failed => |code| return code,
    };
    if (edits.len > 0) rc.editFile(Backend, c.arena(), &c.session.backend, edits) catch |e|
        return switch (e) {
            error.NoWorkTree => rt.fail(err, .e_unsupported, "a bare clone has no .gitissuez", .{}),
            error.InvalidName, error.InvalidValue => rt.fail(
                err,
                .e_invalid_value,
                "that can't go into .gitissuez",
                .{},
            ),
            else => c.fail(err, e),
        };
    return giveConfig(&c, out, err);
}

fn opt(s: Str) ?[]const u8 {
    const v = s.slice();
    return if (v.len == 0) null else v;
}

pub fn issuez_repo_config_add_mirror(
    repo: ?*api.Repo,
    name: Str,
    url: Str,
    alias: Str,
    make_default: bool,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(
            a: Allocator,
            cfg: rc.RepoConfig,
            e: Err,
            n: ?[]const u8,
            u: []const u8,
            al: ?[]const u8,
            d: bool,
        ) !Plan {
            const proposed = switch (rc.proposeMirror(a, cfg, u, null) catch |x| switch (x) {
                error.InvalidUrl => return invalid(e, "not a repository's address"),
                else => |y| return y,
            }) {
                .mirror => |m| m,
                .already => return invalid(e, ".gitissuez names that repository already"),
                .which_forge => return invalid(
                    e,
                    "an instance no forge is known for: forgejo:host/owner/repo or " ++
                        "gitea:host/owner/repo",
                ),
            };
            const mirror_name = n orelse proposed.name;
            rc.checkNewMirror(cfg, mirror_name, al) catch |x| return switch (x) {
                error.InvalidName => invalid(
                    e,
                    "a name is a letter, then letters, digits and -, at most 64",
                ),
                error.InvalidAlias => invalid(
                    e,
                    "the alias is invalid, or another mirror's name or alias",
                ),
                error.NameTaken => invalid(e, "a mirror has that name or alias already"),
            };
            return .{ .edits = try rc.addMirrorEdits(a, cfg, mirror_name, proposed.url, al, d) };
        }
    }.f, .{ opt(name), url.slice(), opt(alias), make_default });
}

fn known(cfg: rc.RepoConfig, err: Err, name: []const u8) ?Plan {
    if (cfg.mirror(name) != null) return null;
    return .{ .failed = rt.notFound(err, name, "no such mirror in .gitissuez") };
}

pub fn issuez_repo_config_remove_mirror(
    repo: ?*api.Repo,
    name: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(a: Allocator, cfg: rc.RepoConfig, e: Err, n: []const u8) !Plan {
            if (known(cfg, e, n)) |p| return p;
            return .{ .edits = try rc.removeMirror(a, cfg, n) };
        }
    }.f, .{name.slice()});
}

pub fn issuez_repo_config_set_mirror_alias(
    repo: ?*api.Repo,
    name: Str,
    alias: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(a: Allocator, cfg: rc.RepoConfig, e: Err, n: []const u8, al: []const u8) !Plan {
            if (known(cfg, e, n)) |p| return p;
            if (!rc.aliasFree(cfg, n, al) or std.ascii.eqlIgnoreCase(al, n))
                return invalid(e, "the alias is invalid, or another mirror's name or alias");
            return .{ .edits = try rc.aliasEdits(a, cfg, n, al) };
        }
    }.f, .{ name.slice(), alias.slice() });
}

pub fn issuez_repo_config_set_mirror_url(
    repo: ?*api.Repo,
    name: Str,
    url: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(a: Allocator, cfg: rc.RepoConfig, e: Err, n: []const u8, u: []const u8) !Plan {
            const edit = rc.urlEdit(a, cfg, n, u) catch |x| return switch (x) {
                error.MirrorNotFound => .{ .failed = rt.notFound(
                    e,
                    n,
                    "no such mirror in .gitissuez",
                ) },
                error.InvalidUrl => invalid(e, "not a repository's address"),
                error.UnknownInstance => invalid(
                    e,
                    "an instance no forge is known for: forgejo:host/owner/repo or " ++
                        "gitea:host/owner/repo",
                ),
                error.RepositoryTaken => invalid(e, "another mirror is that repository"),
                error.OutOfMemory => |y| return y,
            };
            return .{ .edits = if (edit) |one| try a.dupe(rc.Edit, &.{one}) else &.{} };
        }
    }.f, .{ name.slice(), url.slice() });
}

pub fn issuez_repo_config_set_setting(
    repo: ?*api.Repo,
    setting: u32,
    value: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    const s: rc.Setting = switch (@as(api.ConfigSetting, @fromBackingInt(@intCast(setting)))) {
        .default_mirror => .default_mirror,
        .commit_numbers => .commit_numbers,
        .deletions => .deletions,
        .max_deletes => .max_deletes,
        .max_writes => .max_writes,
        .priority_label => .priority_label,
        .workflow_label => .workflow_label,
        else => return rt.badArgument(err, "not an issuez_config_setting"),
    };
    return write(repo, out, err, struct {
        fn f(a: Allocator, cfg: rc.RepoConfig, e: Err, k: rc.Setting, v: []const u8) !Plan {
            return .{ .edits = rc.settingEdits(a, cfg, k, v) catch |x| switch (x) {
                error.InvalidValue => return invalid(e, "not a value this setting takes"),
                else => |y| return y,
            } };
        }
    }.f, .{ s, value.slice() });
}

pub fn issuez_repo_config_set_issue_setting(
    repo: ?*api.Repo,
    setting: u32,
    value: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    const s: rc.IssueSetting = switch (@as(api.IssueSetting, @fromBackingInt(@intCast(setting)))) {
        .workflow_states => .workflow_states,
        .done_states => .done_states,
        .work_days => .work_days,
        .hours_per_day => .hours_per_day,
        else => return rt.badArgument(err, "not an issuez_issue_setting"),
    };
    return write(repo, out, err, struct {
        fn f(a: Allocator, _: rc.RepoConfig, e: Err, k: rc.IssueSetting, v: []const u8) !Plan {
            const edit = rc.issueSettingEdit(a, k, v) catch |x| switch (x) {
                error.InvalidValue => return invalid(e, "not a value this setting takes"),
                else => |y| return y,
            };
            return .{ .edits = try a.dupe(rc.Edit, &.{edit}) };
        }
    }.f, .{ s, value.slice() });
}

pub fn issuez_repo_config_add_person(
    repo: ?*api.Repo,
    name: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(a: Allocator, cfg: rc.RepoConfig, e: Err, n: []const u8) !Plan {
            const p = rc.addPerson(a, cfg, n) catch |x| switch (x) {
                error.InvalidValue => return invalid(e, "a person's name is one line, not blank"),
                else => |y| return y,
            };
            return .{ .edits = try a.dupe(rc.Edit, &.{p.edit}) };
        }
    }.f, .{name.slice()});
}

fn person(cfg: rc.RepoConfig, err: Err, key: []const u8) ?Plan {
    for (cfg.people) |p| if (std.mem.eql(u8, p.key, key)) return null;
    return .{ .failed = rt.notFound(err, key, "no such person in .gitissuez") };
}

pub fn issuez_repo_config_set_person_field(
    repo: ?*api.Repo,
    key: Str,
    field: u32,
    value: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    const which: api.PersonField = @fromBackingInt(@intCast(field));
    if (which != .name and which != .email)
        return rt.badArgument(err, "not an issuez_person_field");
    return write(repo, out, err, struct {
        fn f(
            a: Allocator,
            cfg: rc.RepoConfig,
            e: Err,
            k: []const u8,
            w: api.PersonField,
            v: []const u8,
        ) !Plan {
            if (person(cfg, e, k)) |p| return p;
            if (std.mem.findAny(u8, v, "\r\n") != null) return invalid(e, "one line");
            const edit = rc.personField(k, if (w == .email) .email else .name, v);
            return .{ .edits = try a.dupe(rc.Edit, &.{edit}) };
        }
    }.f, .{ key.slice(), which, value.slice() });
}

pub fn issuez_repo_config_set_person_logins(
    repo: ?*api.Repo,
    key: Str,
    mirror: Str,
    logins: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(
            a: Allocator,
            cfg: rc.RepoConfig,
            e: Err,
            k: []const u8,
            m: []const u8,
            l: []const u8,
        ) !Plan {
            if (person(cfg, e, k)) |p| return p;
            if (known(cfg, e, m)) |p| return p;
            if (std.mem.findAny(u8, l, "\r\n") != null) return invalid(e, "one line");
            return .{ .edits = try rc.personLogins(a, k, m, l) };
        }
    }.f, .{ key.slice(), mirror.slice(), logins.slice() });
}

pub fn issuez_repo_config_remove_person(
    repo: ?*api.Repo,
    key: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(a: Allocator, cfg: rc.RepoConfig, e: Err, k: []const u8) !Plan {
            if (person(cfg, e, k)) |p| return p;
            return .{ .edits = try a.dupe(rc.Edit, &.{rc.removePerson(k)}) };
        }
    }.f, .{key.slice()});
}

pub fn issuez_repo_config_set_view(
    repo: ?*api.Repo,
    view: ?*const api.ConfigView,
    out: Out,
    err: Err,
) callconv(.c) Code {
    const v = view orelse return rt.badArgument(err, "view is NULL");
    const lib: rc.View = .{
        .name = v.name.slice(),
        .key = if (v.key == 0) null else v.key,
        .view = v.view.slice(),
        .filter = v.filter.slice(),
        .scope = if (v.scope.len == 0) "open" else v.scope.slice(),
        .sort = v.sort.slice(),
        .reverse = v.reverse,
        .then = v.then.slice(),
        .then_reverse = v.then_reverse,
        .tree = v.tree,
    };
    return write(repo, out, err, struct {
        fn f(a: Allocator, _: rc.RepoConfig, e: Err, x: rc.View) !Plan {
            return .{ .edits = rc.viewEdits(a, x) catch |y| switch (y) {
                error.InvalidValue => return invalid(
                    e,
                    "a view is list, board, milestones or timeline, its key 5 to 9 or 0, " ++
                        "its name one line of at most 32 bytes",
                ),
                else => |z| return z,
            } };
        }
    }.f, .{lib});
}

pub fn issuez_repo_config_remove_view(
    repo: ?*api.Repo,
    name: Str,
    out: Out,
    err: Err,
) callconv(.c) Code {
    return write(repo, out, err, struct {
        fn f(a: Allocator, cfg: rc.RepoConfig, e: Err, n: []const u8) !Plan {
            for (cfg.views) |v| if (std.mem.eql(u8, v.name, n)) {
                return .{ .edits = try a.dupe(rc.Edit, &.{rc.removeView(n)}) };
            };
            return .{ .failed = rt.notFound(e, n, "no such view in .gitissuez") };
        }
    }.f, .{name.slice()});
}
