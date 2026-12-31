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
    \\usage: git issue mirror <subcommand> [options]
    \\
    \\Set up the forges whose issues `git issue sync` keeps the same as this
    \\repository's, both ways: the [mirror "<name>"] sections of `.gitissuez`,
    \\committed with the code (docs/mirror.md). A clone runs a forge only once
    \\it trusts its URL, and a sync runs them by default only in CI; elsewhere
    \\with --mirror <name>, or --no-remote for the forges only.
    \\
    \\Subcommands:
    \\   add <address>         Add a forge to .gitissuez and trust it here
    \\   remove <mirror>       Remove a forge from .gitissuez; this clone stops trusting it
    \\   status [<mirror>...]  Each forge: trusted here, its last change, what it holds
    \\   trust [<mirror>...]   Trust the forges' URLs in this clone (--off: stop trusting)
    \\   link                  Pair issues on a forge with look-alikes here
    \\   people                Logins seen on the forges that no [person] names
    \\
    \\An address is a repository's web or git URL (https://codeberg.org/acme/app)
    \\or forge:owner/repo, forge:host/owner/repo (github, gitea, forgejo).
    \\Without names, trust asks about each forge on a terminal and takes --all
    \\elsewhere. link: issues on a forge that look like one here (same title,
    \\opened within a minute) wait, neither imported nor sent; --list shows
    \\them, link pairs them, --reject keeps them apart for good. people prints
    \\sections to paste into .gitissuez (one identity per person across forges).
    \\
    \\Options:
    \\   --name <name>     add: the mirror's name (default: from the host, like codeberg)
    \\   --alias <alias>   add: a short name its issue IDs show with (gh: gh#40)
    \\   --default         add: where issues go when there are several mirrors
    \\                     (adding the second makes the first the default)
    \\   --forge <forge>   add: github, gitea or forgejo, for a host git issue can't tell
    \\   --off             trust: stop trusting them
    \\   --all             trust: every forge .gitissuez names, without asking
    \\   --list            link: list the pairs only
    \\   --reject          link: keep them apart for good
    \\   -h, --help        Show this help
    \\
;

pub fn main(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    const sub = if (argv.len > 0) argv[0] else {
        ctx.out.writeAll(help) catch {};
        return common.exit_error;
    };
    if (common.isHelp(sub)) {
        ctx.out.writeAll(help) catch {};
        return common.exit_ok;
    }
    const Sub = enum { add, remove, status, trust, link, people };
    const which = std.meta.stringToEnum(Sub, sub) orelse {
        ctx.err.print(
            "error: unknown mirror command '{s}': add, remove, status, trust, link or people\n",
            .{sub},
        ) catch {};
        return common.exit_error;
    };
    return switch (which) {
        .add => add(B, ctx, argv[1..]),
        .remove => remove(B, ctx, argv[1..]),
        .status => status(B, ctx, argv[1..]),
        .trust => trust(B, ctx, argv[1..]),
        .link => link(B, ctx, argv[1..]),
        .people => people(B, ctx, argv[1..]),
    };
}

/// The mirror `.gitissuez` names `name` (or its alias); null after saying
/// which it names.
pub fn named(ctx: anytype, cfg: repo_config.RepoConfig, name: []const u8) ?repo_config.Mirror {
    if (cfg.byNameOrAlias(name)) |m| return m;
    ctx.err.print("error: .gitissuez names no mirror '{s}'; ", .{name}) catch {};
    if (cfg.mirrors.len == 0) ctx.err.writeAll("it names none") catch {};
    for (cfg.mirrors, 0..) |m, i| {
        ctx.err.print("{s}{s}", .{ if (i == 0) "mirrors: " else ", ", m.name }) catch {};
    }
    ctx.err.writeAll("\n") catch {};
    return null;
}

pub const Selection = struct {
    /// Trusted here: these run.
    run: []const repo_config.Mirror = &.{},
    /// Named, or with none named in `.gitissuez`, but not trusted here.
    untrusted: []const repo_config.Mirror = &.{},
};

/// The mirrors a sync takes: those `names` names, or with none named
/// every one `.gitissuez` names. Null after printing why (exit 2).
pub fn select(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    names: []const []const u8,
) ?Selection {
    const cfg = ctx.repo_config orelse {
        if (names.len == 0) return .{};
        _ = configOrFail(B, ctx);
        return null;
    };
    if (names.len == 0 and cfg.mirrors.len == 0) return .{};
    for (cfg.problems) |p| ctx.err.print(".gitissuez:{d}: {s}\n", .{ p.line, p.message }) catch {};
    const wanted = pick(ctx, cfg, names) orelse return null;
    var run_list: std.ArrayList(repo_config.Mirror) = .empty;
    var untrusted: std.ArrayList(repo_config.Mirror) = .empty;
    for (wanted) |m| {
        const ok = repo_config.trusted(B, ctx.arena, repo.backend, m) catch false;
        (if (ok) &run_list else &untrusted).append(ctx.arena, m) catch {
            _ = common.oom(ctx.err);
            return null;
        };
    }
    return .{ .run = run_list.items, .untrusted = untrusted.items };
}

/// One line on mirrors not trusted here: an error when they were to run,
/// else a note that they were skipped.
pub fn untrustedLine(ctx: anytype, mirrors: []const repo_config.Mirror, skipped: bool) void {
    const w = ctx.err;
    const head = if (skipped) "note: skipped, not" else "error: not";
    w.print("{s} trusted in this clone: ", .{head}) catch {};
    for (mirrors, 0..) |m, i| w.print("{s}{s}", .{ if (i > 0) ", " else "", m.name }) catch {};
    w.writeAll("; check their URLs (git issue mirror status), " ++
        "then git issue mirror trust") catch {};
    for (mirrors) |m| w.print(" {s}", .{m.name}) catch {};
    w.writeAll("\n") catch {};
}

/// `--issue`s, for `mirrors`. Null after printing why (exit 2).
pub fn onlyAll(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    mirrors: []const repo_config.Mirror,
    texts: []const []const u8,
) ?[]issuez.mirror.run.Only {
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
/// Only items a forge refused failed (relations, milestones): the rest
/// landed, and they are sent again next run. A hook may let it pass.
pub const exit_refused: u8 = 3;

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
    /// `--incremental`: what changed, also when the daily full listing is due.
    incremental: bool = false,
    /// `git issue sync`: the remote it merges from before and pushes to
    /// after; the run syncs only the mirror states with it.
    caller_syncs: ?[]const u8 = null,
    /// The caller's merge fetched the mirror states too (`state.fetchSpec`).
    states_fetched: bool = false,
    /// The forge the caller opened for one of the mirrors (`RemoteMirror`):
    /// taken over, with what it read.
    opened: ?*RemoteMirror = null,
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
    if (std.mem.find(u8, text, "://") != null) {
        const at = issueAt(mirrors, text) orelse {
            ctx.err.print("error: --issue {s}: not an issue's URL (.../issues/<n>)\n", .{
                text,
            }) catch {};
            return null;
        };
        const target = at.target orelse {
            ctx.err.print("error: --issue {s}: no mirror of this run is {s}\n", .{
                text, at.path,
            }) catch {};
            return null;
        };
        return .{ .forge = .{ .target = target, .number = at.number } };
    }
    if (std.mem.findScalar(u8, text, '#')) |h| if (h > 0) {
        const name = text[0..h];
        const number = std.fmt.parseInt(u64, text[h + 1 ..], 10) catch {
            ctx.err.print("error: --issue {s}: <mirror>#<n> takes a number\n", .{text}) catch {};
            return null;
        };
        for (mirrors) |m| if (m.isNamed(name))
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

const IssueAt = struct {
    /// The repository's part of the URL, `host/owner/repo`.
    path: []const u8,
    number: u64,
    /// The mirror it is on; null: none of these.
    target: ?[]const u8,
};

/// An issue's URL on a forge (`https://github.com/acme/app/issues/12`);
/// null: not one.
fn issueAt(mirrors: []const repo_config.Mirror, url: []const u8) ?IssueAt {
    const p = std.mem.find(u8, url, "://") orelse return null;
    var rest = url[p + 3 ..];
    if (std.mem.findAny(u8, rest, "?#")) |q| rest = rest[0..q];
    rest = std.mem.trimEnd(u8, rest, "/");
    const at = std.mem.findLast(u8, rest, "/issues/") orelse return null;
    const number = std.fmt.parseInt(u64, rest[at + "/issues/".len ..], 10) catch return null;
    const path = rest[0..at];
    for (mirrors) |m| {
        const r = m.repository() catch continue;
        var buf: [512]u8 = undefined;
        const want = std.fmt.bufPrint(&buf, "{s}/{s}/{s}", .{ r.host, r.owner, r.name }) catch
            continue;
        if (std.ascii.eqlIgnoreCase(path, want))
            return .{ .path = path, .number = number, .target = m.name };
    }
    return .{ .path = path, .number = number, .target = null };
}

/// A webhook's payload is a few hundred KiB at most (GitHub caps an
/// issue's body at 64 KiB).
const max_event_bytes = 8 << 20;

/// `--event <file>`: the event's issue among `only` gets what the event
/// showed of it (`issuez.mirror.run.Seen`), so the run leaves it when the
/// mirror saw as much. An event about no issue, or about another, changes
/// nothing. False after printing why.
pub fn withEvent(
    comptime B: type,
    ctx: *context.Context(B),
    mirrors: []const repo_config.Mirror,
    only: []issuez.mirror.run.Only,
    path: []const u8,
) bool {
    const bytes = ctx.readFile(path, max_event_bytes) catch |e| {
        if (e == error.OutOfMemory) {
            _ = common.oom(ctx.err);
            return false;
        }
        ctx.err.print("error: --event {s}: {s}\n", .{ path, switch (e) {
            error.FileNotFound => "no such file",
            error.FileTooLarge => "too large for an event",
            else => "could not read it",
        } }) catch {};
        return false;
    };
    const ev = issuez.mirror.event.parse(ctx.arena, bytes) catch |e| {
        if (e == error.OutOfMemory) {
            _ = common.oom(ctx.err);
            return false;
        }
        ctx.err.print("error: --event {s}: not an event's JSON\n", .{path}) catch {};
        return false;
    } orelse return true;
    const at = issueAt(mirrors, ev.url) orelse return true;
    const target = at.target orelse return true;
    for (only) |*o| switch (o.*) {
        .forge => |*f| if (f.number == at.number and std.mem.eql(u8, f.target, target)) {
            f.seen = ev.seen;
        },
        .issue => {},
    };
    return true;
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

/// A mirror whose repository is the git remote's own (a Forgejo or GitHub
/// repository that is also `origin`), opened before the merge: its API
/// says whether the remote's refs moved, and the run goes on with it.
pub const RemoteMirror = struct {
    /// In the `mirrors` it was opened from.
    index: usize,
    name: []const u8,
    conn: forge_mod.Connection,
    /// `run` has it, and closes it.
    taken: bool = false,

    pub fn deinit(rm: *RemoteMirror) void {
        if (!rm.taken) rm.conn.deinit();
    }
};

/// The mirror among `mirrors` whose repository the remote's URL names,
/// opened; null when none is, or it reads one by one (`gh`, `gt`).
pub fn openRemoteMirror(
    comptime B: type,
    ctx: *context.Context(B),
    backend: *B,
    mirrors: []const repo_config.Mirror,
    remote: []const u8,
    transport: ?[]const u8,
) ?RemoteMirror {
    const arena = ctx.arena;
    if (!issuez.backend.contract.isValidRemoteName(remote)) return null;
    const there = (imp.cli.remoteRepo(arena, backend, remote) catch null) orelse return null;
    for (mirrors, 0..) |m, i| {
        const r = m.repository() catch continue;
        if (!std.ascii.eqlIgnoreCase(r.host, there.host) or
            !std.ascii.eqlIgnoreCase(r.owner, there.owner) or
            !std.ascii.eqlIgnoreCase(r.name, there.name)) continue;
        // A setup it can't open (a bad issue.transport) gets no probe, and
        // the mirror or the sender says why. One it opens with a warning (a
        // token store others may read) is probed: a token may come from
        // elsewhere. The warning is said here, once a command
        // (`Context.store_warned`): maybe nothing else opens the forge.
        var said: std.Io.Writer.Allocating = .init(arena);
        const err = ctx.err;
        ctx.err = &said.writer;
        const opened = forge_mod.open(B, ctx, r, .{
            .mirror = m.name,
            .transport = transport,
        });
        ctx.err = err;
        var conn = opened orelse return null;
        err.writeAll(said.written()) catch {};
        if (!conn.forge.readsAtOnce()) {
            conn.deinit();
            return null;
        }
        return .{ .index = i, .name = m.name, .conn = conn };
    }
    return null;
}

/// The mirrors `.gitissuez` names that this clone trusts, said nothing
/// about: those a sync that runs none may still ask about the remote.
pub fn trustedMirrors(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
) []const repo_config.Mirror {
    const cfg = ctx.repo_config orelse return &.{};
    var out: std.ArrayList(repo_config.Mirror) = .empty;
    for (cfg.mirrors) |m| {
        if (!(repo_config.trusted(B, ctx.arena, repo.backend, m) catch false)) continue;
        out.append(ctx.arena, m) catch return &.{};
    }
    return out.items;
}

/// Whether the remote has what this clone fetched from it last, by its
/// forge's API: then the merge needs no fetch (and its connection, which
/// is most of a sync with nothing to do). When the mirror runs (`options`),
/// its states too, and its first reads go in the same round. False when
/// unsure.
pub fn remoteUnchanged(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    rm: *RemoteMirror,
    remote: []const u8,
    /// The run's, for its first listing's `since` (`run.listingSince`);
    /// null when no mirror runs.
    options: ?issuez.mirror.run.Options,
    /// The run lists the forge's issues: not with `--issue` or `--event`,
    /// which read theirs by number.
    lists: bool,
    now: i64,
) bool {
    const arena = ctx.arena;
    const backend = repo.backend;
    // The branches of open patches are followed too, and only a fetch says
    // where they are.
    if (comptime issuez.patches.supported(B)) {
        const followed = issuez.Patches(B).init(repo, null).refspecs(arena, remote);
        if ((followed catch return false).len > 0) return false;
    }
    const forge = &rm.conn.forge;
    const sync = issuez.sync;
    const spaces = sync.fetched_namespaces;
    // The refs of each, the repository, the account, the milestones, issues.
    var reads: [spaces.len + 1 + 4]contract.Read = undefined;
    var names: [spaces.len + 1][]const u8 = undefined;
    for (spaces, 0..) |ns, k| names[k] = ns.refPrefix()["refs/".len .. ns.refPrefix().len - 1];
    names[spaces.len] = "issuez-mirror";
    // Without the mirror its states aren't fetched either.
    const checked = if (options == null) names[0..spaces.len] else names[0..];
    for (checked, 0..) |n, k| reads[k] = .{ .refs = n };
    // The repository too: a 404 for refs says none only where it is seen.
    reads[checked.len] = .repo;
    var n_reads = checked.len + 1;
    if (options) |o| {
        reads[n_reads..][0..2].* = .{ .user, .milestones };
        n_reads += 2;
        // The first page of issues, as the run will list them if the state
        // here is the remote's.
        if (lists) if (issuez.mirror.state.Store(B).init(backend, rm.name)) |store_v| {
            var store = store_v;
            if (store.load(arena, null) catch null) |st| {
                const r = forge.repository();
                reads[n_reads] = .{ .issues = issuez.mirror.run.listingSince(&st, o, now, r) };
                n_reads += 1;
            }
        } else |_| {};
    }
    const Reads = struct {
        fn run(f: @TypeOf(forge), a: std.mem.Allocator, r: []const contract.Read) bool {
            f.prefetch(a, r) catch return false;
            return true;
        }
    };
    // While the forge answers, what the merge reads here anyway: the refs
    // and the issues (kept, `OpenOptions.cache_reads`).
    var pending = ctx.io.concurrent(Reads.run, .{ forge, arena, reads[0..n_reads] }) catch null;
    _ = backend.listRefs(arena, "refs/issues/") catch {};
    if (pending != null) _ = repo.loadAll(arena) catch {};
    const read = if (pending) |*p| p.await(ctx.io) else Reads.run(forge, arena, reads[0..n_reads]);
    if (!read) return false;
    forge.check(arena) catch return false;
    for (checked, 0..) |n, k| {
        const mine = (if (k < spaces.len)
            sync.recordRef(arena, remote, .seen, spaces[k], "")
        else
            issuez.mirror.state.asidePrefix(arena, remote)) catch return false;
        const had = backend.listRefs(arena, mine) catch return false;
        const there = forge.refs(arena, n) catch return false;
        if (had.len != there.len) return false;
        var by_name: std.StringHashMapUnmanaged([]const u8) = .empty;
        for (there) |x| by_name.put(arena, x.name["refs/".len + n.len + 1 ..], x.sha) catch
            return false;
        for (had) |x| {
            const sha = by_name.get(x.name[mine.len..]) orelse return false;
            const hex = x.oid.hex();
            if (!std.ascii.eqlIgnoreCase(sha, hex.slice())) return false;
        }
    }
    return true;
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
    // Logins an import before the mirror learnt from profiles' emails.
    const caches = arena.alloc(cmd_export.UserCache, mirrors.len) catch
        return common.oom(ctx.err);
    var conns = arena.alloc(forge_mod.Connection, mirrors.len) catch return common.oom(ctx.err);
    var opened: usize = 0;
    defer for (conns[0..opened]) |*c| c.deinit();
    // The default: the only mirror of the file, or the one it names.
    const default_name: ?[]const u8 = if (cfg) |c|
        (if (c.defaultMirror()) |d| d.name else null)
    else if (mirrors.len == 1) mirrors[0].name else null;
    for (mirrors, 0..) |m, i| {
        const given = if (flags.opened) |o| o.index == i and !o.taken else false;
        if (given) {
            conns[i] = flags.opened.?.conn;
            flags.opened.?.taken = true;
        } else conns[i] = forgeOf(B, ctx, m, flags.transport) orelse
            return setupFailed(ctx, flags, m.name, error.InvalidProvider, "");
        opened += 1;
        forges[i] = conns[i].forge;
        const is_default = m.is_default or
            if (default_name) |d| std.mem.eql(u8, d, m.name) else false;
        caches[i] = .{};
        caches[i].load(B, ctx, local_repo, forges[i].repository().forge);
        const t: M.Target = .{
            .name = m.name,
            .forge = &forges[i],
            .is_default = is_default,
            .logins = .{ .context = &caches[i], .call = cmd_export.UserCache.loginOf },
        };
        targets.append(arena, t) catch return common.oom(ctx.err);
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
        const hub = if (remoteUnchecked(B, ctx, local_repo.backend, remote, mirrors))
            remote
        else
            null;
        if (visibilityRefuses(B, ctx, cfg, mirrors, forges, hub)) |no|
            return setupFailed(ctx, flags, no.mirror, no.err, no.problem);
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
            const fetched = flags.states_fetched and flags.caller_syncs != null;
            _ = issuez.mirror.state.fetchStates(B, arena, repo.backend, name, fetched) catch |e|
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
        .incremental = flags.incremental,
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

/// A mirror that couldn't run, in `flags.result`'s failures (exit 2).
fn setupFailed(
    ctx: anytype,
    flags: RunFlags,
    name: []const u8,
    err: anyerror,
    problem: []const u8,
) u8 {
    const p = flags.result orelse return exit_setup;
    const failures = ctx.arena.dupe(issuez.mirror.run.Failure, &.{.{
        .target = name,
        .number = null,
        .err = err,
        .problem = problem,
    }}) catch return common.oom(ctx.err);
    p.* = .{ .pulled = &.{}, .pushed = &.{}, .failures = failures };
    return exit_setup;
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

/// The same visibility gate for a single-destination export. Sending
/// (`send.zig`) has none: what goes there is only yours, and only to the
/// default mirror the project named, or the remote's own forge.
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
    return visibilityRefuses(B, ctx, cfg, &.{mirror}, one, null) == null;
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
    const parsed = (issuez.import.cli.remoteRepo(ctx.arena, backend, name) catch return true) orelse
        return true;
    for (mirrors) |m| {
        const r = m.repository() catch continue;
        if (std.ascii.eqlIgnoreCase(r.host, parsed.host) and
            std.ascii.eqlIgnoreCase(r.owner, parsed.owner) and
            std.ascii.eqlIgnoreCase(r.name, parsed.name)) return false;
    }
    return true;
}

const Refusal = struct { mirror: []const u8, err: anyerror, problem: []const u8 = "" };

/// Decision 10: no push to a forge more public than the most private
/// one in the set, unless this clone allows it. Null when fine; else
/// the mirror refused, printed.
fn visibilityRefuses(
    comptime B: type,
    ctx: *context.Context(B),
    cfg: ?*const repo_config.RepoConfig,
    mirrors: []const repo_config.Mirror,
    forges: []AnyForge,
    /// The git remote's name when it isn't among `mirrors`: it may be
    /// private.
    hub_unchecked: ?[]const u8,
) ?Refusal {
    const configured = if (cfg) |c| c.mirrors else &.{};
    if (mirrors.len < 2 and configured.len == 0 and hub_unchecked == null) return null;
    const oom: Refusal = .{ .mirror = mirrors[0].name, .err = error.OutOfMemory };
    const private = ctx.arena.alloc(bool, mirrors.len) catch return oom;
    // Uninspected sources are not proof that the hub has only public data.
    // `why` names the first such source, or private mirror, for the error.
    var why: []const u8 = "";
    if (hub_unchecked) |name| why = std.fmt.allocPrint(
        ctx.arena,
        "the git remote '{s}' wasn't checked and may be private",
        .{name},
    ) catch return oom;
    var any_private = hub_unchecked != null;
    for (configured) |source| {
        for (mirrors) |m| {
            const from = source.repository() catch continue;
            const to = m.repository() catch continue;
            if (from.eql(to)) break;
        } else {
            if (!any_private) why = std.fmt.allocPrint(
                ctx.arena,
                "mirror '{s}' wasn't checked by this run and may be private",
                .{source.name},
            ) catch return oom;
            any_private = true;
        }
    }
    if (mirrors.len == 1 and !any_private) return null;
    for (forges, private, mirrors) |*f, *p, m| {
        p.* = f.isPrivate(ctx.arena) catch |e| {
            // The connection's, which goes before the arena.
            const problem = ctx.arena.dupe(u8, f.problem()) catch "";
            ctx.err.print("error: mirror '{s}': {s}\n", .{
                m.name, if (problem.len > 0) problem else @errorName(e),
            }) catch {};
            return .{ .mirror = m.name, .err = e, .problem = problem };
        };
        if (p.* and !any_private) why = std.fmt.allocPrint(
            ctx.arena,
            "mirror '{s}' ({s}) is private",
            .{ m.name, m.url },
        ) catch return oom;
        any_private = any_private or p.*;
    }
    if (!any_private) return null;
    const backend = ctx.backend catch |e| return .{ .mirror = mirrors[0].name, .err = e };
    for (mirrors, private) |m, p| {
        if (p) continue;
        const key = std.fmt.allocPrint(ctx.arena, "issue.mirror.{s}.allowpublic", .{m.name}) catch
            return oom;
        const allowed = backend.configGet(ctx.arena, key) catch null;
        if (allowed) |v| if (std.ascii.eqlIgnoreCase(v, "true")) continue;
        ctx.err.print(
            "error: mirror '{s}' ({s}) is public, and {s}:\n" ++
                "       its issues could be published there. If that is what you want:\n" ++
                "       git config issue.mirror.{s}.allowPublic true\n",
            .{ m.name, m.url, why, m.name },
        ) catch {};
        return .{ .mirror = m.name, .err = error.Public };
    }
    return null;
}

pub fn exitOf(result: issuez.mirror.run.Result) u8 {
    // The write budget or a rate limit, in whatever phase: again later, but
    // only when nothing else failed.
    var later = false;
    var refused = false;
    if (result.stopped) |e| if (stopped(e)) {
        later = true;
    } else return common.exit_error;
    for (result.failures) |f| if (f.refused) {
        refused = true;
    } else if (stopped(f.err)) {
        later = true;
    } else return common.exit_error;
    for (result.pushed) |p| {
        if (p.stopped) |e| if (stopped(e)) {
            later = true;
        } else return common.exit_error;
        for (p.failures) |f| if (f.refused) {
            refused = true;
        } else if (stopped(f.err)) {
            later = true;
        } else return common.exit_error;
    }
    if (later) return common.exit_tempfail;
    if (result.held.len > 0) return exit_setup;
    if (refused) return exit_refused;
    return common.exit_ok;
}

fn stopped(err: anyerror) bool {
    return err == error.WriteBudget or err == error.RateLimited;
}

pub fn printResult(ctx: anytype, result: issuez.mirror.run.Result, flags: RunFlags) void {
    const w = ctx.out;
    var changed = result.held.len > 0 or result.failures.len > 0 or result.stopped != null or
        result.milestones_linked > 0 or result.links.len > 0 or result.planned.len > 0;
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
    if (result.milestones_linked > 0) w.print(
        "{s}{d} issue(s) linked to the catalog milestone their milestone names\n",
        .{ pre, result.milestones_linked },
    ) catch {};
    if (result.current > 0) w.print(
        "{s}{d} issue(s) as the mirror saw them there already: not read\n",
        .{ pre, result.current },
    ) catch {};
    var imported: u32 = 0;
    for (result.pulled) |p| imported += p.imported;
    if (flags.dry_run and imported > 0) w.print(
        "[dry-run] The {d} issue(s) a run would import aren't here yet: what it then " ++
            "sends back for them, and the forges' milestones, aren't in this preview.\n",
        .{imported},
    ) catch {};
    for (result.pushed) |p| {
        const nothing = p.writes == 0 and p.failures.len == 0 and p.stopped == null;
        if (nothing and !flags.dry_run) continue;
        w.print("{s}{f}:\n", .{ pre, p.repository }) catch {};
        cmd_export.printResult(ctx, p, flags.dry_run);
    }
    for (result.links) |l| w.print("{s}{s}: #{d} {s} #{d}\n", .{
        pre,
        l.target,
        l.number,
        switch (l.kind) {
            .blocked_by => if (l.add) "blocked by" else "no longer blocked by",
            .child => if (l.add) "parent of" else "no longer parent of",
        },
        l.other,
    }) catch {};
    for (result.planned) |p| if (p.number) |n|
        w.print("{s}{s} #{d}: {s}\n", .{ pre, p.target, n, p.what }) catch {}
    else
        w.print("{s}{s}: {s}\n", .{ pre, p.target, p.what }) catch {};
    for (result.held) |h| w.print(
        "held: {s} #{d}: {s} (more than mirrors.maxDeletes; --confirm lets them through)\n",
        .{ h.target, h.number, h.what },
    ) catch {};
    for (result.failures) |f| {
        // The forge that stopped the run: said below.
        if (result.stopped) |e| if (f.err == e and f.number == null) continue;
        // A problem is " (resets at ...)" to follow the error, or its own words.
        const sep: []const u8 = if (f.problem.len == 0 or f.problem[0] == ' ') "" else ": ";
        const refused: []const u8 = if (f.refused) "refused: " else "";
        if (f.refused and f.number != null) ctx.err.print("error: {s}: #{d}: {s}{s}{s}{s}\n", .{
            f.target, f.number.?, refused, @errorName(f.err), sep, f.problem,
        }) catch {} else ctx.err.print("error: {s}: {s}{s}{s}{s}\n", .{
            f.target, refused, @errorName(f.err), sep, f.problem,
        }) catch {};
    }
    if (result.stopped) |e| ctx.err.print("error: {s}\nRun it again to go on.\n", .{
        if (result.problem.len > 0) result.problem else @errorName(e),
    }) catch {};
}

fn resultJson(s: *json.Stringify, result: issuez.mirror.run.Result) json.Error!void {
    try s.beginObject();
    try resultFields(s, result, null);
    try s.endObject();
}

/// A run's fields, in an object the caller opened; with no run (no
/// mirrors), empty ones. `problem`: what failed, when the run doesn't say.
pub fn resultFields(
    s: *json.Stringify,
    run_result: ?issuez.mirror.run.Result,
    problem: ?[]const u8,
) json.Error!void {
    const result = run_result orelse {
        for ([_][]const u8{ "pulled", "pushed", "held", "failures", "links", "planned" }) |f| {
            try s.objectField(f);
            try s.beginArray();
            try s.endArray();
        }
        try s.objectField("milestones_linked");
        try s.write(0);
        try s.objectField("current");
        try s.write(0);
        try s.objectField("stopped");
        try s.write(null);
        try s.objectField("problem");
        try s.write(problem);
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
        for (p.failures) |f| {
            try s.beginObject();
            try failureFields(s, "id", f.id, f.number, f.err, f.problem);
            try s.objectField("refused");
            try s.write(f.refused);
            try s.endObject();
        }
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
    for (result.failures) |f| {
        try s.beginObject();
        try failureFields(s, "target", f.target, f.number, f.err, f.problem);
        try s.objectField("refused");
        try s.write(f.refused);
        try s.endObject();
    }
    try s.endArray();
    try s.objectField("links");
    try s.write(result.links);
    try s.objectField("planned");
    try s.write(result.planned);
    try s.objectField("milestones_linked");
    try s.write(result.milestones_linked);
    try s.objectField("current");
    try s.write(result.current);
    try s.objectField("stopped");
    try s.write(if (result.stopped) |e| @errorName(e) else null);
    try s.objectField("problem");
    try s.write(if (result.problem.len > 0) result.problem else problem);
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
    try failureFields(s, key, value, number, err, problem);
    try s.endObject();
}

fn failureFields(
    s: *json.Stringify,
    key: []const u8,
    value: []const u8,
    number: ?u64,
    err: anyerror,
    problem: []const u8,
) json.Error!void {
    try s.objectField(key);
    try s.write(value);
    try s.objectField("number");
    try s.write(number);
    try s.objectField("error");
    try s.write(@errorName(err));
    try s.objectField("problem");
    try s.write(if (problem.len > 0) problem else null);
}

fn status(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var names: std.ArrayList([]const u8) = .empty;
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror status",
        .help = help,
        .positionals = .{ .words = &names },
    })) |exit| return exit;
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = configOrFail(B, ctx) orelse return exit_setup;
    const mirrors = pick(ctx, cfg, names.items) orelse return exit_setup;
    const issues = repo.loadAll(ctx.arena) catch |e| return common.repoFailed(B, ctx, e);
    const w = ctx.out;
    var zone = issuez.local_time.load(ctx.io, ctx.gpa, ctx.environ_map);
    defer zone.deinit(ctx.gpa);
    for (mirrors) |m| {
        const trusted = repo_config.trusted(B, ctx.arena, repo.backend, m) catch false;
        const is_default = if (cfg.defaultMirror()) |d| std.mem.eql(u8, d.name, m.name) else false;
        w.print("{s}{s}{s}{s}: {s}{s}\n", .{
            m.name,
            if (m.alias != null) " (" else "",
            m.alias orelse "",
            if (m.alias != null) ")" else "",
            m.url,
            if (is_default and cfg.mirrors.len > 1) " (default)" else "",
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
        const linked = issuez.mirror.exporter.linkedCount(r, issues);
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

/// The mirrors `names` names, in `.gitissuez`'s order; every one when
/// none. Null after saying a name is unknown.
fn pick(
    ctx: anytype,
    cfg: repo_config.RepoConfig,
    names: []const []const u8,
) ?[]const repo_config.Mirror {
    if (names.len == 0) return cfg.mirrors;
    for (names) |n| _ = named(ctx, cfg, n) orelse return null;
    var out: std.ArrayList(repo_config.Mirror) = .empty;
    for (cfg.mirrors) |m| for (names) |n| {
        if (!m.isNamed(n)) continue;
        out.append(ctx.arena, m) catch {
            _ = common.oom(ctx.err);
            return null;
        };
        break;
    };
    return out.items;
}

fn trust(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var off = false;
    var all = false;
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror trust",
        .help = help,
        .positionals = .{ .words = &names },
        .flags = &.{
            .{ "--off", .{ .on = &off } },
            .{ "--all", .{ .on = &all } },
        },
    })) |exit| return exit;
    if (all and names.items.len > 0)
        return common.fail(ctx.err, "error: --all or names, not both\n");
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = configOrFail(B, ctx) orelse return exit_setup;
    const mirrors = pick(ctx, cfg, names.items) orelse return exit_setup;
    if (names.items.len == 0 and !all) {
        // Every forge, unnamed: only with a look at their URLs.
        if (!(std.Io.File.stdin().isTty(ctx.io) catch false)) return common.fail(
            ctx.err,
            "error: name the mirrors, or --all for every one .gitissuez names\n",
        );
        for (mirrors) |m| ctx.err.print("  {s}: {s}\n", .{ m.name, m.url }) catch {};
        const question = if (off) "Stop trusting these here?" else "Trust these in this clone?";
        if (!yes(ctx, question)) return common.exit_ok;
    }
    for (mirrors) |m| {
        if (off) {
            repo_config.untrust(B, ctx.arena, repo.backend, m.name) catch |e|
                return common.repoFailed(B, ctx, e);
            ctx.out.print("Not trusted here now: {s}\n", .{m.name}) catch {};
            continue;
        }
        const value = repo_config.trust(B, ctx.arena, repo.backend, m) catch |e|
            return common.repoFailed(B, ctx, e);
        ctx.out.print("Trusted {s}: {s}\n", .{ m.name, value }) catch {};
    }
    return common.exit_ok;
}

/// `question [y/N]` on stderr, answered on stdin (a terminal).
fn yes(ctx: anytype, question: []const u8) bool {
    ctx.err.print("{s} [y/N] ", .{question}) catch {};
    ctx.err.flush() catch {};
    var buf: [256]u8 = undefined;
    var rd = std.Io.File.stdin().readerStreaming(ctx.io, &buf);
    const line = rd.interface.takeDelimiter('\n') catch null;
    const answer = std.mem.trim(u8, line orelse return false, " \t\r\n");
    return answer.len > 0 and (answer[0] == 'y' or answer[0] == 'Y');
}

/// `mirror add`: a forge into `.gitissuez`, as `proposeMirror` makes it
/// of the address, trusted here; then what to do next.
fn add(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var address: ?[]const u8 = null;
    var name_flag: ?[]const u8 = null;
    var forge_text: ?[]const u8 = null;
    var alias: ?[]const u8 = null;
    var make_default = false;
    var primary = false;
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror add",
        .help = help,
        .positionals = .{ .only = .{ &address, "one address only" } },
        .flags = &.{
            .{ "--name", .{ .text = &name_flag } },
            .{ "--alias", .{ .text = &alias } },
            .{ "--forge", .{ .text = &forge_text } },
            .{ "--default", .{ .on = &make_default } },
            // The old name of --default.
            .{ "--primary", .{ .on = &primary } },
        },
    })) |exit| return exit;
    make_default = make_default or primary;
    const text = address orelse
        return common.missing(ctx.err, "mirror", "the forge's address is required");
    const given: ?contract.Forge = if (forge_text) |f| contract.Forge.parse(f) orelse
        return common.fail(ctx.err, "error: --forge must be github, gitea or forgejo\n") else null;
    const arena = ctx.arena;
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = ctx.repo_config orelse repo_config.RepoConfig{};
    const proposal = repo_config.proposeMirror(arena, cfg, text, given) catch |e| switch (e) {
        error.OutOfMemory => return common.oom(ctx.err),
        error.InvalidUrl => {
            ctx.err.print(
                "error: not a repository's address: {s}\n" ++
                    "       like https://codeberg.org/acme/app or forgejo:host/acme/app\n",
                .{text},
            ) catch {};
            return common.exit_error;
        },
    };
    const proposed = switch (proposal) {
        .mirror => |m| m,
        .already => |n| {
            ctx.err.print("error: .gitissuez names that repository already: '{s}'\n", .{
                n,
            }) catch {};
            return exit_setup;
        },
        .which_forge => |host| {
            ctx.err.print("error: which forge runs {s}? --forge github, gitea or forgejo\n", .{
                host,
            }) catch {};
            return common.exit_error;
        },
    };
    const m: repo_config.Mirror = .{
        .name = name_flag orelse proposed.name,
        .url = proposed.url,
        .alias = alias,
    };
    repo_config.checkNewMirror(cfg, m.name, alias) catch |e| switch (e) {
        error.InvalidName => return common.fail(
            ctx.err,
            "error: --name: a letter, then letters, digits and -, at most 64\n",
        ),
        error.InvalidAlias => return common.fail(ctx.err, "error: --alias: a letter, then " ++
            "letters, digits and -, and no other mirror's name or alias\n"),
        error.NameTaken => {
            ctx.err.print("error: .gitissuez names a mirror '{s}' already; --name another\n", .{
                m.name,
            }) catch {};
            return exit_setup;
        },
    };
    const edits = repo_config.addMirrorEdits(arena, cfg, m.name, m.url, alias, make_default) catch
        return common.oom(ctx.err);
    if (!editConfig(B, ctx, repo, edits)) return common.exit_error;
    // The second mirror: the first stays where issues go.
    const kept_default: ?[]const u8 = if (!make_default and cfg.mirrors.len == 1 and
        cfg.settings.default == null) cfg.mirrors[0].name else null;
    // Added here by you: trusted here.
    _ = repo_config.trust(B, arena, repo.backend, m) catch |e| return common.repoFailed(B, ctx, e);
    const w = ctx.out;
    w.print("Added {s} ({s}) to .gitissuez{s}, trusted in this clone.", .{
        m.name, m.url, if (make_default) " as the default" else "",
    }) catch {};
    if (kept_default) |d| w.print(
        " {s} is the default: issues go there with several mirrors.",
        .{d},
    ) catch {};
    w.writeAll(" Next:\n") catch {};
    const r = m.repository() catch unreachable;
    const step = "  {s: <46} {s}\n";
    if (!hasToken(B, ctx, r, m.name)) w.print(step, .{
        std.fmt.allocPrint(arena, "git issue auth login --host {s}", .{r.host}) catch "",
        std.fmt.allocPrint(arena, "a token for {s}", .{r.forge.displayName()}) catch "",
    }) catch {};
    w.print(step, .{
        std.fmt.allocPrint(arena, "git issue sync --mirror {s} --dry-run", .{m.name}) catch "",
        "what a sync would do",
    }) catch {};
    w.print(step, .{ "git add .gitissuez && git commit", "share it with every clone" }) catch {};
    return common.exit_ok;
}

/// A token for `r` in the environment or saved by `auth login`; the
/// helpers (git credential, gh, gt) aren't asked.
fn hasToken(
    comptime B: type,
    ctx: *context.Context(B),
    r: contract.Repository,
    name: []const u8,
) bool {
    var o = forge_mod.tokenOptions(B, ctx, .{ .mirror = name });
    o.git_credential = false;
    o.upstream_files = false;
    o.tools = false;
    const token_mod = issuez.auth.token;
    const found = token_mod.resolve(ctx.io, ctx.arena, ctx.environ_map, r.forge, r.host, o) catch
        return false;
    return found != null;
}

fn remove(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var name: ?[]const u8 = null;
    if (common.parseArgs(ctx, argv, .{
        .command = "mirror remove",
        .help = help,
        .positionals = .{ .only = .{ &name, "one mirror at a time" } },
    })) |exit| return exit;
    const n = name orelse return common.missing(ctx.err, "mirror", "the mirror's name is required");
    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const cfg = configOrFail(B, ctx) orelse return exit_setup;
    const m = named(ctx, cfg, n) orelse return exit_setup;
    const edits = repo_config.removeMirror(ctx.arena, cfg, m.name) catch return common.oom(ctx.err);
    if (!editConfig(B, ctx, repo, edits)) return common.exit_error;
    repo_config.untrust(B, ctx.arena, repo.backend, m.name) catch |e|
        return common.repoFailed(B, ctx, e);
    ctx.out.print(
        "Removed {s} from .gitissuez; this clone doesn't trust it now. Its issues stay, " ++
            "here and there.\nCommit .gitissuez to share that.\n",
        .{m.name},
    ) catch {};
    return common.exit_ok;
}

/// `.gitissuez` with `edits`; false after saying why not.
fn editConfig(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    edits: []const repo_config.Edit,
) bool {
    repo_config.editFile(B, ctx.arena, repo.backend, edits) catch |e| {
        switch (e) {
            error.NoWorkTree => _ = common.fail(
                ctx.err,
                "error: a bare clone has no .gitissuez to change\n",
            ),
            error.InvalidName, error.InvalidValue => _ = common.fail(
                ctx.err,
                "error: that can't go into .gitissuez\n",
            ),
            else => _ = common.repoFailed(B, ctx, e),
        }
        return false;
    };
    return true;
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
    people_mod.write(arena, w, found) catch {};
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
    const m: repo_config.Mirror = .{ .name = name, .url = url, .is_default = true };
    // Upstream's provider sync: the forge only, no git remote.
    return run(B, ctx, repo, ctx.repoConfig(), &.{m}, .{
        .dry_run = dry_run,
        .import_state = state,
        .full = true,
        .transport = transport,
        .remote = false,
    });
}

test "exitOf: refused items alone exit 3; the write budget 75; any other failure 1" {
    const Failure = issuez.mirror.run.Failure;
    const refused: Failure = .{
        .target = "codeberg",
        .number = 5,
        .err = error.Rejected,
        .problem = "",
        .refused = true,
    };
    var other = refused;
    other.refused = false;
    var budget = other;
    budget.err = error.WriteBudget;
    try std.testing.expectEqual(exit_refused, exitOf(.{
        .pulled = &.{},
        .pushed = &.{},
        .failures = &.{refused},
    }));
    try std.testing.expectEqual(common.exit_tempfail, exitOf(.{
        .pulled = &.{},
        .pushed = &.{},
        .failures = &.{ refused, budget },
    }));
    try std.testing.expectEqual(common.exit_error, exitOf(.{
        .pulled = &.{},
        .pushed = &.{},
        .failures = &.{ refused, other },
    }));
    // Again later only when nothing else failed, in whatever phase.
    const down: issuez.mirror.exporter.Failure = .{
        .id = "",
        .number = 5,
        .err = error.BadResponse,
        .problem = "",
    };
    var spent = down;
    spent.err = error.WriteBudget;
    var push: issuez.mirror.exporter.Result = .{
        .target = "codeberg",
        .repository = try issuez.import.contract.Repository.parse("forgejo:acme/app"),
        .done = &.{},
        .failures = &.{spent},
        .writes = 0,
        .stopped = error.WriteBudget,
    };
    try std.testing.expectEqual(common.exit_tempfail, exitOf(.{
        .pulled = &.{},
        .pushed = &.{push},
        .failures = &.{},
    }));
    push.failures = &.{ down, spent };
    try std.testing.expectEqual(common.exit_error, exitOf(.{
        .pulled = &.{},
        .pushed = &.{push},
        .failures = &.{budget},
    }));
    // Held deletes (2) before what was refused (3).
    try std.testing.expectEqual(exit_setup, exitOf(.{
        .pulled = &.{},
        .pushed = &.{},
        .failures = &.{refused},
        .held = &.{.{ .target = "codeberg", .number = 9, .what = "delete" }},
    }));
}
