//! The forges `.gitissuez` names: `git issue mirror` sets them up (status,
//! trust, people, link), `git issue sync` runs them (`run`, `select`,
//! docs/mirror.md). `git issue sync <provider>` runs one, upstream's way.

const std = @import("std");
const issuez = @import("issuez");
const context = @import("../context.zig");
const common = @import("../common.zig");
const json = @import("../json.zig");
const cmd_import = @import("import.zig");
const cmd_export = @import("export.zig");
const forge_mod = @import("../forge.zig");

const imp = issuez.import;
const contract = imp.contract;
const repo_config = issuez.repo_config;
const AnyForge = imp.connect.AnyForge;

pub const help =
    \\usage: git issue mirror status
    \\       git issue mirror trust [<name>...]
    \\       git issue mirror people
    \\       git issue mirror link [--reject] [--list]
    \\
    \\Set up the forges `.gitissuez` names ([mirror "<name>"]), whose issues
    \\`git issue sync` keeps the same as this repository's, both ways (see
    \\docs/mirror.md). Running them is git issue sync's: --mirror <name>
    \\picks some, --no-remote leaves the git remote out.
    \\
    \\status  each mirror: trusted here, its last change, what it holds
    \\trust   trust the URLs `.gitissuez` names, in this clone's git config;
    \\        a mirror runs only once trusted
    \\link    issues on a forge that look like one here (same title, opened
    \\        within a minute) wait, neither imported nor sent; --list shows
    \\        them, link pairs them, --reject keeps them apart for good
    \\people  logins seen on the mirrors that no [person] names, as sections
    \\        to paste into .gitissuez (one identity per person across forges)
    \\
    \\Options:
    \\   -h, --help          Show this help
    \\
;

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "status")) return status(B, ctx, argv[1..]);
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "trust")) return trust(B, ctx, argv[1..]);
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "people")) return people(B, ctx, argv[1..]);
    if (argv.len > 0 and std.mem.eql(u8, argv[0], "link")) return link(B, ctx, argv[1..]);
    if (argv.len > 0 and common.isHelp(argv[0])) {
        ctx.out.writeAll(help) catch {};
        return common.exit_ok;
    }
    ctx.err.writeAll(
        "error: the mirrors run with git issue sync now:\n" ++
            "       git issue sync                    the remote and every mirror trusted here\n" ++
            "       git issue sync --mirror <name>    only that one (repeatable)\n" ++
            "       git issue sync --no-remote        the forges only\n" ++
            "       with --issue, --full, --dry-run, --confirm, --max-writes, --json\n",
    ) catch {};
    return exit_setup;
}

/// The mirrors a sync runs: those `names` names, which must be trusted,
/// or with none named every one this clone trusts (the others are
/// skipped with the hint). Null after printing why (exit 2); empty when
/// there is none.
pub fn select(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    names: []const []const u8,
) ?[]const repo_config.Mirror {
    const cfg = ctx.repo_config orelse {
        if (names.len == 0) return &.{};
        _ = configOrFail(B, ctx);
        return null;
    };
    if (names.len == 0 and cfg.mirrors.len == 0) return &.{};
    for (cfg.problems) |p| ctx.err.print(".gitissuez:{d}: {s}\n", .{ p.line, p.message }) catch {};
    for (names) |n| if (cfg.mirror(n) == null) {
        ctx.err.print("error: .gitissuez names no mirror '{s}'\n", .{n}) catch {};
        return null;
    };
    var chosen: std.ArrayList(repo_config.Mirror) = .empty;
    for (cfg.mirrors) |m| {
        if (names.len > 0) {
            for (names) |n| {
                if (std.mem.eql(u8, n, m.name)) break;
            } else continue;
        }
        if (repo_config.trusted(B, ctx.arena, repo.backend, m) catch false) {
            chosen.append(ctx.arena, m) catch {
                _ = common.oom(ctx.err);
                return null;
            };
        } else if (names.len > 0) {
            ctx.err.print(
                "error: mirror '{s}' ({s}) isn't trusted in this clone; check the URL, then " ++
                    "run `git issue mirror trust {s}`\n",
                .{ m.name, m.url, m.name },
            ) catch {};
            return null;
        } else ctx.err.print(
            "note: mirror '{s}' isn't trusted in this clone, skipped: " ++
                "check {s}, then git issue mirror trust {s}\n",
            .{ m.name, m.url, m.name },
        ) catch {};
    }
    return chosen.items;
}

/// `--issue`s, for `mirrors`. Null after printing why (exit 2).
pub fn onlyAll(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    mirrors: []const repo_config.Mirror,
    texts: []const []const u8,
) ?[]const issuez.mirror.run.Only {
    var only: std.ArrayList(issuez.mirror.run.Only) = .empty;
    for (texts) |t| {
        const o = onlyOf(B, ctx, repo, mirrors, t) orelse return null;
        only.append(ctx.arena, o) catch {
            _ = common.oom(ctx.err);
            return null;
        };
    }
    return only.items;
}

pub const exit_setup: u8 = 2;

pub const RunFlags = struct {
    dry_run: bool = false,
    import_state: contract.StateFilter = .all,
    link: bool = false,
    reject: bool = false,
    confirm: bool = false,
    quiet: bool = false,
    json: bool = false,
    max_writes: u32 = 500,
    /// `--transport`.
    transport: ?[]const u8 = null,
    /// Sync the clone's git remote (`git issue sync`'s) before and after.
    remote: bool = true,
    /// `--issue`: only these.
    only: []const issuez.mirror.run.Only = &.{},
    /// `--full`: list every issue.
    full: bool = false,
    /// `git issue sync`: the remote it merges from before and pushes to
    /// after; the run syncs only the mirror states with it.
    caller_syncs: ?[]const u8 = null,
    /// Print the result (text or JSON); else only `result` gets it.
    print: bool = true,
    result: ?*?issuez.mirror.run.Result = null,
};

/// `--issue`: an issue's URL on a mirror's forge
/// (`https://github.com/acme/app/issues/12`), `<mirror>#<n>`, or an issue
/// here (an ID prefix, `#n`). Null after printing why.
fn onlyOf(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    mirrors: []const repo_config.Mirror,
    text: []const u8,
) ?issuez.mirror.run.Only {
    if (std.mem.find(u8, text, "://")) |p| {
        var rest = text[p + 3 ..];
        if (std.mem.findAny(u8, rest, "?#")) |q| rest = rest[0..q];
        rest = std.mem.trimEnd(u8, rest, "/");
        const not_url = "error: --issue {s}: not an issue's URL (.../issues/<n>)\n";
        const at = std.mem.findLast(u8, rest, "/issues/") orelse {
            ctx.err.print(not_url, .{text}) catch {};
            return null;
        };
        const number = std.fmt.parseInt(u64, rest[at + "/issues/".len ..], 10) catch {
            ctx.err.print(not_url, .{text}) catch {};
            return null;
        };
        const path = rest[0..at];
        for (mirrors) |m| {
            const r = m.repository() catch continue;
            var buf: [512]u8 = undefined;
            const want = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ r.host, r.owner, r.name }) catch
                continue;
            if (std.ascii.eqlIgnoreCase(path, want))
                return .{ .forge = .{ .target = m.name, .number = number } };
        }
        ctx.err.print("error: --issue {s}: no mirror of this run is {s}\n", .{
            text, path,
        }) catch {};
        return null;
    }
    if (std.mem.findScalar(u8, text, '#')) |h| if (h > 0) {
        const name = text[0..h];
        const number = std.fmt.parseInt(u64, text[h + 1 ..], 10) catch {
            ctx.err.print("error: --issue {s}: <mirror>#<n> takes a number\n", .{text}) catch {};
            return null;
        };
        for (mirrors) |m| if (std.mem.eql(u8, m.name, name))
            return .{ .forge = .{ .target = m.name, .number = number } };
        ctx.err.print("error: --issue {s}: no mirror of this run is named '{s}'\n", .{
            text, name,
        }) catch {};
        return null;
    };
    const ref = common.resolveOne(B, repo, ctx.arena, ctx.err, text) orelse return null;
    const id = ctx.arena.dupe(u8, ref.id()) catch {
        _ = common.oom(ctx.err);
        return null;
    };
    return .{ .issue = id };
}

fn configOrFail(comptime B: type, ctx: *context.Context(B)) ?repo_config.RepoConfig {
    const cfg = ctx.repo_config orelse {
        _ = common.fail(ctx.err, "error: no .gitissuez with [mirror \"<name>\"] sections here " ++
            "(see docs/mirror.md)\n");
        return null;
    };
    for (cfg.problems) |p| ctx.err.print(".gitissuez:{d}: {s}\n", .{ p.line, p.message }) catch {};
    if (cfg.mirrors.len == 0) {
        _ = common.fail(ctx.err, "error: .gitissuez names no mirror ([mirror \"<name>\"])\n");
        return null;
    }
    return cfg;
}

/// The forge a mirror names, made in the arena.
fn forgeOf(
    comptime B: type,
    ctx: *context.Context(B),
    m: repo_config.Mirror,
    transport: ?[]const u8,
) ?forge_mod.Connection {
    const r = repositoryOf(ctx, m) orelse return null;
    return forge_mod.open(B, ctx, r, .{ .mirror = m.name, .transport = transport });
}

/// The repository a mirror names; errors printed.
fn repositoryOf(ctx: anytype, m: repo_config.Mirror) ?contract.Repository {
    return m.repository() catch {
        ctx.err.print(
            "error: mirror '{s}': url is forge:owner/repo or forge:host/owner/repo, not {s}\n",
            .{ m.name, m.url },
        ) catch {};
        return null;
    };
}

pub fn run(
    comptime B: type,
    ctx: *context.Context(B),
    local_repo: issuez.engine.Repo(B),
    cfg: ?*const repo_config.RepoConfig,
    mirrors: []const repo_config.Mirror,
    flags: RunFlags,
) u8 {
    const arena = ctx.arena;
    const M = issuez.mirror.Mirror(B, AnyForge);
    var targets: std.ArrayList(M.Target) = .empty;
    var forges = arena.alloc(AnyForge, mirrors.len) catch return common.oom(ctx.err);
    var conns = arena.alloc(forge_mod.Connection, mirrors.len) catch return common.oom(ctx.err);
    var opened: usize = 0;
    defer for (conns[0..opened]) |*c| c.deinit();
    for (mirrors, 0..) |m, i| {
        conns[i] = forgeOf(B, ctx, m, flags.transport) orelse return exit_setup;
        opened += 1;
        forges[i] = conns[i].forge;
        targets.append(arena, .{ .name = m.name, .forge = &forges[i], .primary = m.primary }) catch
            return common.oom(ctx.err);
    }
    var lock: cmd_export.Lock = .{};
    if (!flags.dry_run) lock = cmd_export.Lock.take(B, ctx) orelse return common.exit_tempfail;
    defer lock.release(ctx);

    // The git remote first: other clones' issues, and other hosts' states.
    const remote: ?[]const u8 = if (flags.caller_syncs) |r|
        r
    else if (!flags.remote)
        null
    else
        issuez.sync.defaultRemote(B, arena, local_repo.backend) catch |e| switch (e) {
            error.UnknownIssueRemote => return common.fail(
                ctx.err,
                "error: git config issue.remote names no remote here\n",
            ),
            else => |x| {
                common.reportRepoError(B, ctx, x);
                return common.exit_error;
            },
        };
    if (!flags.dry_run) {
        const hub = remoteUnchecked(B, ctx, local_repo.backend, remote, mirrors);
        if (!visibilityOk(B, ctx, cfg, mirrors, forges, hub)) return exit_setup;
    }
    var repo = local_repo;
    var preview: if (B == issuez.GitProcess) ?B.Import else ?void = null;
    defer if (B == issuez.GitProcess) if (preview) |*p| {
        p.deinit();
    };
    if (remote) |name| {
        if (flags.caller_syncs == null) {
            if (B == issuez.GitProcess and flags.dry_run) {
                preview = repo.backend.beginSyncPreview(arena, name) catch |e|
                    return failed(B, ctx, "opening a preview for", name, e);
                repo.backend = &preview.?.git;
            }
            const s = issuez.sync.Sync(B).fromRepo(repo);
            const check = flags.dry_run and B != issuez.GitProcess;
            _ = s.merge(arena, name, .{ .check = check }) catch |e|
                return failed(B, ctx, "merging from", name, e);
        }
        if (!flags.dry_run or B == issuez.GitProcess) {
            _ = issuez.mirror.state.fetchStates(B, arena, repo.backend, name) catch |e|
                return failed(B, ctx, "fetching the mirror states from", name, e);
        }
    }

    var m = M.init(repo, targets.items);
    m.config = cfg;
    m.remote = remote;
    const result = m.run(arena, .{
        .dry_run = flags.dry_run,
        .import_state = flags.import_state,
        .max_writes = flags.max_writes,
        .max_deletes = if (cfg) |c| c.settings.max_deletes else 10,
        .confirm = flags.confirm,
        .link = flags.link,
        .reject = flags.reject,
        .deletions = if (cfg) |c| c.settings.deletions == .mirror else true,
        .only = flags.only,
        .full = flags.full,
    }) catch |e| {
        if (e == error.OutOfMemory) return common.oom(ctx.err);
        common.reportRepoError(B, ctx, e);
        return common.exit_error;
    };

    if (flags.result) |p| p.* = result;
    if (remote) |name| if (!flags.dry_run and flags.caller_syncs == null) {
        const s = issuez.sync.Sync(B).fromRepo(repo);
        _ = s.push(arena, name, .{ .fetch = false }) catch |e|
            return failed(B, ctx, "pushing to", name, e);
        const code = publishStates(B, ctx, repo, name, mirrors);
        if (code != common.exit_ok) return code;
    };
    if (!flags.print) return exitOf(result);
    if (flags.json) {
        var s = json.begin(ctx.out);
        resultJson(&s, result) catch |e| return json.failed(ctx.err, e);
        json.end(&s) catch |e| return json.failed(ctx.err, e);
    } else printResult(ctx, result, flags);
    return exitOf(result);
}

pub fn publishStates(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    remote: []const u8,
    mirrors: []const repo_config.Mirror,
) u8 {
    const names = ctx.arena.alloc([]const u8, mirrors.len) catch return common.oom(ctx.err);
    for (names, mirrors) |*name, m| name.* = m.name;
    const states = issuez.mirror.state;
    const refused = states.pushStates(B, ctx.arena, repo.backend, remote, names) catch |e|
        return failed(B, ctx, "pushing the mirror states to", remote, e);
    for (refused) |r| ctx.err.print(
        "warning: {s} on {s} moved meanwhile (another host mirrors too?); kept ours here\n",
        .{ r, remote },
    ) catch {};
    return if (refused.len == 0) common.exit_ok else common.exit_tempfail;
}

fn failed(
    comptime B: type,
    ctx: *context.Context(B),
    what: []const u8,
    remote: []const u8,
    e: anyerror,
) u8 {
    ctx.err.print("error: {s} {s}: ", .{ what, remote }) catch {};
    common.reportRepoError(B, ctx, e);
    return common.exit_error;
}

/// The same visibility gate for a single-destination export or delivery.
pub fn canPublish(comptime B: type, ctx: *context.Context(B), forge: *AnyForge) bool {
    const cfg = if (ctx.repo_config) |*c| c else return true;
    if (cfg.mirrors.len == 0) return true;
    const r = forge.repository();
    const mirror = for (cfg.mirrors) |m| {
        const configured = m.repository() catch continue;
        if (r.eql(configured)) break m;
    } else repo_config.Mirror{
        .name = issuez.mirror.state.exportName(ctx.arena, r) catch return false,
        .url = r.canonical(ctx.arena) catch return false,
    };
    const one: *[1]AnyForge = @ptrCast(forge);
    return visibilityOk(B, ctx, cfg, &.{mirror}, one, false);
}

/// The git remote holds this repository's issues too: one that isn't
/// among the mirrors run (another server, a path, a repository the run
/// doesn't check) may be private, and counts as unchecked.
fn remoteUnchecked(
    comptime B: type,
    ctx: *context.Context(B),
    backend: anytype,
    remote: ?[]const u8,
    mirrors: []const repo_config.Mirror,
) bool {
    const name = remote orelse return false;
    const key = std.fmt.allocPrint(ctx.arena, "remote.{s}.url", .{name}) catch return true;
    const url = (backend.configGet(ctx.arena, key) catch return true) orelse return true;
    const parsed = (issuez.import.cli.parseRemoteUrl(ctx.arena, url) catch return true) orelse
        return true;
    for (mirrors) |m| {
        const r = m.repository() catch continue;
        if (std.ascii.eqlIgnoreCase(r.host, parsed.host) and
            std.ascii.eqlIgnoreCase(r.owner, parsed.owner) and
            std.ascii.eqlIgnoreCase(r.name, parsed.name)) return false;
    }
    return true;
}

/// Decision 10: no push to a forge more public than the most private
/// one in the set, unless this clone allows it.
fn visibilityOk(
    comptime B: type,
    ctx: *context.Context(B),
    cfg: ?*const repo_config.RepoConfig,
    mirrors: []const repo_config.Mirror,
    forges: []AnyForge,
    /// The git remote isn't among `mirrors`: it may be private.
    hub_unchecked: bool,
) bool {
    const configured = if (cfg) |c| c.mirrors else &.{};
    if (mirrors.len < 2 and configured.len == 0 and !hub_unchecked) return true;
    const private = ctx.arena.alloc(bool, mirrors.len) catch return false;
    // Uninspected sources are not proof that the hub has only public data.
    var any_private = hub_unchecked;
    for (configured) |source| {
        for (mirrors) |m| {
            const from = source.repository() catch continue;
            const to = m.repository() catch continue;
            if (from.eql(to)) break;
        } else any_private = true;
    }
    if (mirrors.len == 1 and !any_private) return true;
    for (forges, private, mirrors) |*f, *p, m| {
        p.* = f.isPrivate(ctx.arena) catch |e| {
            ctx.err.print("error: mirror '{s}': {s}\n", .{
                m.name, if (f.problem().len > 0) f.problem() else @errorName(e),
            }) catch {};
            return false;
        };
        any_private = any_private or p.*;
    }
    if (!any_private) return true;
    const backend = ctx.backend catch return false;
    for (mirrors, private) |m, p| {
        if (p) continue;
        const key = std.fmt.allocPrint(ctx.arena, "issue.mirror.{s}.allowpublic", .{m.name}) catch
            return false;
        const allowed = backend.configGet(ctx.arena, key) catch null;
        if (allowed) |v| if (std.ascii.eqlIgnoreCase(v, "true")) continue;
        ctx.err.print(
            "error: mirror '{s}' ({s}) is public, and another mirror or the git remote is " ++
                "private or was not checked: its issues could be published there.\n" ++
                "       If that is what you want: " ++
                "git config issue.mirror.{s}.allowPublic true\n",
            .{ m.name, m.url, m.name },
        ) catch {};
        return false;
    }
    return true;
}

pub fn exitOf(result: issuez.mirror.run.Result) u8 {
    if (result.stopped) |e|
        return if (e == error.RateLimited) common.exit_tempfail else common.exit_error;
    for (result.pushed) |p| if (p.stopped) |e| {
        if (e == error.RateLimited or e == error.WriteBudget) return common.exit_tempfail;
        return common.exit_error;
    };
    if (result.failures.len > 0) return common.exit_error;
    for (result.pushed) |p| if (p.failures.len > 0) return common.exit_error;
    if (result.held.len > 0) return exit_setup;
    return common.exit_ok;
}

pub fn printResult(ctx: anytype, result: issuez.mirror.run.Result, flags: RunFlags) void {
    const w = ctx.out;
    var changed = result.held.len > 0 or result.failures.len > 0 or result.stopped != null;
    for (result.pulled) |p| {
        changed = changed or p.imported + p.applied + p.linked + p.transferred > 0;
    }
    for (result.pushed) |p| {
        changed = changed or p.writes > 0 or p.failures.len > 0 or p.stopped != null;
    }
    if (flags.quiet and !changed) return;
    const pre = if (flags.dry_run) "[dry-run] " else "";
    for (result.pulled) |p| {
        const moved = p.imported + p.applied + p.kept_here + p.linked + p.transferred;
        const markers = p.foreign_markers + p.unknown_markers + p.sent + p.hidden + p.unhidden;
        if (moved + p.proposed + p.wrong_closes + markers == 0) continue;
        w.print("{s}{s}: {d} issue(s) imported, {d} change(s) taken in", .{
            pre, p.target, p.imported, p.applied,
        }) catch {};
        if (p.kept_here > 0) w.print(", {d} older than here (sent back)", .{p.kept_here}) catch {};
        if (p.linked > 0) w.print(", {d} copies linked", .{p.linked}) catch {};
        if (p.transferred > 0) w.print(", {d} transferred away", .{p.transferred}) catch {};
        if (p.proposed > 0)
            w.print(", {d} look like issues here (git issue mirror link)", .{p.proposed}) catch {};
        if (p.hidden > 0) w.print(
            ", {d} comments hidden there (deleted here and elsewhere)",
            .{p.hidden},
        ) catch {};
        if (p.unhidden > 0) w.print(", {d} unhidden there (restored here)", .{p.unhidden}) catch {};
        if (p.sent > 0) w.print(
            ", {d} sent from their clones by people who can't push",
            .{p.sent},
        ) catch {};
        if (p.foreign_markers > 0) w.print(
            ", {d} marked as copies by someone else (taken as theirs)",
            .{p.foreign_markers},
        ) catch {};
        if (p.unknown_markers > 0) w.print(
            ", {d} copies of what this repository doesn't have (left alone)",
            .{p.unknown_markers},
        ) catch {};
        if (p.wrong_closes > 0)
            w.print(", {d} closed by a commit naming another issue (reopened)", .{
                p.wrong_closes,
            }) catch {};
        w.writeAll("\n") catch {};
    }
    for (result.pushed) |p| {
        const nothing = p.writes == 0 and p.failures.len == 0 and p.stopped == null;
        if (nothing and !flags.dry_run) continue;
        w.print("{s}{f}:\n", .{ pre, p.repository }) catch {};
        cmd_export.printResult(ctx, p, flags.dry_run);
    }
    for (result.held) |h| w.print(
        "held: {s} #{d}: {s} (more than mirrors.maxDeletes; --confirm lets them through)\n",
        .{ h.target, h.number, h.what },
    ) catch {};
    for (result.failures) |f| {
        // A problem is " (resets at ...)" to follow the error, or its own words.
        const sep: []const u8 = if (f.problem.len == 0 or f.problem[0] == ' ') "" else ": ";
        ctx.err.print("error: {s}: {s}{s}{s}\n", .{
            f.target, @errorName(f.err), sep, f.problem,
        }) catch {};
    }
    if (result.stopped) |e| ctx.err.print("error: {s}\nRun it again to go on.\n", .{
        if (result.problem.len > 0) result.problem else @errorName(e),
    }) catch {};
}

fn resultJson(s: *json.Stringify, result: issuez.mirror.run.Result) json.Error!void {
    try s.beginObject();
    try resultFields(s, result);
    try s.endObject();
}

/// A run's fields, in an object the caller opened; with no run (no
/// mirrors), empty ones.
pub fn resultFields(s: *json.Stringify, run_result: ?issuez.mirror.run.Result) json.Error!void {
    const result = run_result orelse {
        for ([_][]const u8{ "pulled", "pushed", "held", "failures" }) |f| {
            try s.objectField(f);
            try s.beginArray();
            try s.endArray();
        }
        try s.objectField("stopped");
        try s.write(null);
        try s.objectField("problem");
        try s.write(null);
        return;
    };
    try s.objectField("pulled");
    try s.write(result.pulled);
    try s.objectField("pushed");
    try s.beginArray();
    for (result.pushed) |p| {
        try s.beginObject();
        try s.objectField("target");
        try s.write(p.target);
        try s.objectField("repository");
        try s.print("\"{f}\"", .{p.repository});
        try s.objectField("writes");
        try s.write(p.writes);
        try s.objectField("created");
        try s.write(p.count(.created));
        try s.objectField("updated");
        try s.write(p.count(.updated));
        try s.objectField("deleted");
        try s.write(p.count(.deleted));
        try s.objectField("failures");
        try s.beginArray();
        for (p.failures) |f| try failureJson(s, "id", f.id, f.number, f.err, f.problem);
        try s.endArray();
        try s.objectField("stopped");
        try s.write(if (p.stopped) |e| @errorName(e) else null);
        try s.objectField("problem");
        try s.write(if (p.problem.len > 0) p.problem else null);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("held");
    try s.write(result.held);
    try s.objectField("failures");
    try s.beginArray();
    for (result.failures) |f| try failureJson(s, "target", f.target, f.number, f.err, f.problem);
    try s.endArray();
    try s.objectField("stopped");
    try s.write(if (result.stopped) |e| @errorName(e) else null);
    try s.objectField("problem");
    try s.write(if (result.problem.len > 0) result.problem else null);
}

/// What failed: an issue (`id`) or a forge (`target`), with the forge's
/// own words.
pub fn failureJson(
    s: *json.Stringify,
    key: []const u8,
    value: []const u8,
    number: ?u64,
    err: anyerror,
    problem: []const u8,
) json.Error!void {
    try s.beginObject();
    try s.objectField(key);
    try s.write(value);
    try s.objectField("number");
    try s.write(number);
    try s.objectField("error");
    try s.write(@errorName(err));
    try s.objectField("problem");
    try s.write(if (problem.len > 0) problem else null);
    try s.endObject();
}

fn status(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror status",
        .help = help,
        .positionals = .none,
    })) |exit| return exit;
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = configOrFail(B, ctx) orelse return exit_setup;
    const issues = repo.loadAll(ctx.arena) catch |e| return common.repoFailed(B, ctx, e);
    const w = ctx.out;
    var zone = issuez.local_time.load(ctx.io, ctx.gpa, ctx.environ_map);
    defer zone.deinit(ctx.gpa);
    for (cfg.mirrors) |m| {
        const trusted = repo_config.trusted(B, ctx.arena, repo.backend, m) catch false;
        w.print("{s}: {s}{s}\n", .{
            m.name, m.url, if (m.primary) " (primary)" else "",
        }) catch {};
        if (!trusted)
            w.print("  not trusted here: git issue mirror trust {s}\n", .{m.name}) catch {};
        if (forgeOf(B, ctx, m, null)) |conn| {
            var c = conn;
            defer c.deinit();
            w.print("  via {s}\n", .{c.describe(ctx.arena) catch "?"}) catch {};
        }
        var store = issuez.mirror.state.Store(B).init(repo.backend, m.name) catch {
            w.writeAll("  not a valid mirror name\n") catch {};
            continue;
        };
        const st = (store.load(ctx.arena, null) catch null) orelse {
            w.writeAll("  never run\n") catch {};
            continue;
        };
        const r = m.repository() catch continue;
        var linked: usize = 0;
        for (issues) |i| for (i.provider_ids) |pid| {
            if (r.numberOf(pid) != null) {
                linked += 1;
                break;
            }
        };
        const changed: common.IsoDate = .{
            .time = st.last_run,
            .tz = @intCast(@divFloor(zone.offsetAt(st.last_run), 60)),
        };
        w.print("  {d} of {d} issues there; last change {f}\n", .{
            linked, issues.len, changed,
        }) catch {};
        if (linked < issues.len)
            w.print("  {d} still to go over (a big repository takes several runs)\n", .{
                issues.len - linked,
            }) catch {};
        if (st.gone.items.len > 0)
            w.print("  {d} transferred away\n", .{st.gone.items.len}) catch {};
    }
    return common.exit_ok;
}

fn trust(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror trust",
        .help = help,
        .positionals = .{ .words = &names },
    })) |exit| return exit;
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = configOrFail(B, ctx) orelse return exit_setup;
    const backend = repo.backend;
    for (names.items) |name| {
        for (cfg.mirrors) |m| {
            if (std.mem.eql(u8, name, m.name)) break;
        } else {
            ctx.err.print("error: unknown mirror '{s}'\n", .{name}) catch {};
            return exit_setup;
        }
    }
    for (cfg.mirrors) |m| {
        if (names.items.len > 0) {
            for (names.items) |n| {
                if (std.mem.eql(u8, n, m.name)) break;
            } else continue;
        }
        const value = repo_config.trust(B, ctx.arena, backend, m) catch |e|
            return common.repoFailed(B, ctx, e);
        ctx.out.print("Trusted {s}: {s}\n", .{ m.name, value }) catch {};
    }
    return common.exit_ok;
}

fn link(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var reject = false;
    var list = false;
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror link",
        .help = help,
        .positionals = .none,
        .flags = &.{
            .{ "--reject", .{ .on = &reject } },
            .{ "--list", .{ .on = &list } },
        },
    })) |exit| return exit;
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = configOrFail(B, ctx) orelse return exit_setup;
    var pending: usize = 0;
    for (cfg.mirrors) |m| {
        var store = issuez.mirror.state.Store(B).init(repo.backend, m.name) catch continue;
        const st = (store.load(ctx.arena, null) catch null) orelse continue;
        for (st.proposals.items) |p| {
            pending += 1;
            const issue = (repo.find(ctx.arena, p.uuid) catch null) orelse continue;
            ctx.out.print("{s} #{d} looks like {s}: {s}\n", .{
                m.name, p.number, issuez.shortId(p.uuid), issue.title,
            }) catch {};
        }
    }
    if (list or pending == 0) {
        if (pending == 0) ctx.out.writeAll("No pairs wait.\n") catch {};
        return common.exit_ok;
    }
    for (cfg.mirrors) |m| {
        const ok = repo_config.trusted(B, ctx.arena, repo.backend, m) catch false;
        if (!ok) {
            ctx.err.print("error: mirror '{s}' isn't trusted here\n", .{m.name}) catch {};
            return exit_setup;
        }
    }
    return run(B, ctx, repo, &cfg, cfg.mirrors, .{
        .link = !reject,
        .reject = reject,
        .max_writes = cfg.settings.max_writes,
    });
}

fn people(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror people",
        .help = help,
        .positionals = .none,
    })) |exit| return exit;
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = configOrFail(B, ctx) orelse return exit_setup;
    const arena = ctx.arena;
    const issues = repo.loadAll(arena) catch |e| return common.repoFailed(B, ctx, e);
    const people_mod = issuez.mirror.people;
    const authors = people_mod.authors(arena, issues) catch return common.oom(ctx.err);
    const found = people_mod.suggest(arena, cfg, authors) catch return common.oom(ctx.err);
    const w = ctx.out;
    if (found.len == 0) {
        w.writeAll("Every login seen on the mirrors has a [person] in .gitissuez.\n") catch {};
        return common.exit_ok;
    }
    w.writeAll("# Logins seen on the mirrors without a [person]; check, add an email,\n" ++
        "# and paste into .gitissuez:\n") catch {};
    people_mod.write(w, found) catch {};
    return common.exit_ok;
}

/// `git issue sync github:owner/repo`: upstream's provider sync, both
/// ways with one forge, as a mirror of one.
pub fn syncProvider(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var provider: ?[]const u8 = null;
    var dry_run = false;
    var state_text: ?[]const u8 = null;
    var transport: ?[]const u8 = null;
    if (common.parseArgs(ctx, argv, .{
        .command = "sync",
        .help = @import("merge.zig").sync_help,
        .positionals = .{ .first = &provider },
        .flags = &.{
            .{ "--dry-run", .{ .on = &dry_run } },
            .{ "--state", .{ .text = &state_text } },
            .{ "--transport", .{ .text = &transport } },
        },
    })) |exit| return exit;
    const state = contract.StateFilter.parse(state_text orelse "open") orelse
        return common.fail(ctx.err, "error: --state must be open, closed, or all\n");
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const t = cmd_import.target(B, ctx, "sync", provider, null, null, null) orelse
        return common.exit_error;
    const r = t.repository;
    const name = cmd_export.stateName(ctx.arena, r) catch return common.oom(ctx.err);
    const url = (if (std.mem.eql(u8, r.host, r.forge.defaultHost()))
        std.fmt.allocPrint(ctx.arena, "{f}", .{r})
    else
        r.canonical(ctx.arena)) catch return common.oom(ctx.err);
    const m: repo_config.Mirror = .{ .name = name, .url = url, .primary = true };
    // Upstream's provider sync: the forge only, no git remote.
    return run(B, ctx, repo, if (ctx.repo_config) |*c| c else null, &.{m}, .{
        .dry_run = dry_run,
        .import_state = state,
        .full = true,
        .transport = transport,
        .remote = false,
    });
}
