//! `git issue merge <remote> [--check] [--no-fetch]`
//! `git issue push <remote>`
//! `git issue sync [<remote>]` (merge, the mirrors, push: `sync`)

const std = @import("std");
const context = @import("../context.zig");
const common = @import("../common.zig");
const output = @import("../sync_output.zig");
const cmd_mirror = @import("mirror.zig");
const cmd_send = @import("../send.zig");
const json = @import("../json.zig");
const issuez = @import("issuez");

pub const merge_help =
    \\usage: git issue merge <remote> [options]
    \\
    \\Fetch issues from a remote and merge them into the local issues.
    \\Divergent issues get a merge commit; issues whose remote history is
    \\unrelated or was rewritten are quarantined (left alone, reported).
    \\
    \\Options:
    \\   --check       Report what would happen; change nothing
    \\   --no-fetch    Use the already fetched refs/remotes/<remote>/issues/
    \\   -h, --help    Show this help
    \\
;

pub const push_help =
    \\usage: git issue push <remote> [options]
    \\
    \\Push local issue changes to a remote. If the remote has newer changes,
    \\they are merged first and the push is retried. Your new issues and
    \\comments go to the mirror's forge as you first (the default with
    \\several), where this clone trusts it and you saved a token for it
    \\(not in CI). With git config issue.<remote>.send true they go there
    \\in place of the push (see git issue sync --help).
    \\
    \\Options:
    \\   --no-send     Send nothing to the forge as you: push
    \\   -h, --help    Show this help
    \\
;

pub const sync_help =
    \\usage: git issue sync [<remote>] [options]
    \\       git issue sync <provider>:<owner>/<repo> [--dry-run]
    \\
    \\Make this repository's issues, the remote's and the forges'
    \\`.gitissuez` names the same: merge from the remote, run the mirrors
    \\this clone trusts (what changed on each forge comes in, each forge
    \\gets what it lacks), then push. <remote> is a remote's name, or a URL
    \\or path (its refs are kept under url-<hash>); without it, the one git
    \\config issue.remote names, else origin. Only what changed or failed
    \\on the forges is printed. A forge's own issues sync both ways with
    \\<provider>:<owner>/<repo> (github, gitea, forgejo; another instance
    \\before the owner, forgejo:<host>/<owner>/<repo>), as upstream's.
    \\
    \\Trusting a mirror only allows its URL: a sync runs the mirrors by
    \\default only in CI (CI set), elsewhere with --mirror, or always with
    \\git config issue.mirrorOnSync true (false: not in CI either).
    \\
    \\Without push access, your own issues, comments and reactions can go
    \\to the forge as you instead (.gitissuez's mirror, the default with
    \\several, else the remote's forge, with your token): asked once when
    \\a push is refused, or set with git config issue.<remote>.send true.
    \\Once the repository's mirror has brought them in, the next sync
    \\takes its copy.
    \\
    \\With push access, your new issues and comments, and edits of what
    \\you posted, go to the mirror's forge (the default with several) as
    \\you before the push when this clone trusts it and you saved a token
    \\for it (not in CI); the repository's mirror links them instead of
    \\posting copies. git config issue.<remote>.send false sends nothing,
    \\ever.
    \\
    \\Options:
    \\   --mirror <name>     Only this mirror (repeatable); it must be trusted
    \\   --no-mirror         Don't run the mirrors
    \\   --no-send           Send nothing to the forge as you: push
    \\   --no-remote         The forges only: no merge from or push to a git remote
    \\   --issue <issue>     Only this issue on the forges (repeatable): its URL on a
    \\                       mirror's forge, <mirror>#<n>, or one here (an ID prefix,
    \\                       #n). Read by its number instead of listing each forge,
    \\                       for an event or webhook; a full sync catches the rest
    \\   --event <file>      The event's payload ($GITHUB_EVENT_PATH): its --issue
    \\                       is left unread when the mirror saw it that late already
    \\   --full              List every issue on every forge, not only what changed
    \\                       since the last run (done at least once a day: deletes,
    \\                       transfers and reactions there show only then)
    \\   --incremental       Only what changed since the last run, also when the
    \\                       daily listing of every issue is due: for a pre-push
    \\                       hook, while CI's scheduled sync lists them (a mirror's
    \\                       first run lists every issue all the same)
    \\   --dry-run           Preview the merge, the forge changes and what would be
    \\                       sent as you, without changing this clone's refs or
    \\                       sending anything
    \\   --confirm           Let through deletes held by mirrors.maxDeletes
    \\   --max-writes <n>    At most n writes per forge (default mirrors.maxWrites, 500)
    \\   --transport <t>     auto, http or cli (default: issue.transport, else auto)
    \\   --quiet             Print nothing unless something changed or failed
    \\   --json              The forges' result as JSON, with the remote's (remote)
    \\   -h, --help          Show this help
    \\
    \\Exit status: 0 done; 1 something failed (what landed stays); 2 the
    \\setup (no or untrusted mirrors, visibility) or held deletes; 3 only
    \\items a forge refused (sent again next run); 75 try again later
    \\(a rate limit, the write budget, another run). Made for
    \\cron and CI too: a run that stops goes on with the next.
    \\
;

pub const Mode = enum { merge, push, sync };

pub fn main(
    comptime B: type,
    ctx: *context.Context(B),
    argv: []const []const u8,
    mode: Mode,
) u8 {
    const arena = ctx.arena;
    const name = @tagName(mode);
    var remote: ?[]const u8 = null;
    if (mode == .sync) return sync(B, ctx, argv);
    var check = false;
    var fetch = true;
    var send = true;
    const merge_flags = [_]common.Flag{
        .{ "--check", .{ .on = &check } },
        .{ "--no-fetch", .{ .off = &fetch } },
    };
    const push_flags = [_]common.Flag{.{ "--no-send", .{ .off = &send } }};
    if (common.parseArgs(ctx, argv, .{
        .command = name,
        .help = switch (mode) {
            .merge => merge_help,
            .push => push_help,
            .sync => sync_help,
        },
        .positionals = .{ .only = .{ &remote, "unexpected argument" } },
        .flags = switch (mode) {
            .merge => &merge_flags,
            .push => &push_flags,
            .sync => &.{},
        },
    })) |exit| return exit;
    const r = remote orelse return common.missing(ctx.err, name, "remote name is required");
    // A name, or a URL or path: its refs go under `url-<hash>`.
    if (!issuez.backend.contract.isValidRemoteTarget(r)) {
        ctx.err.print("error: invalid remote name '{s}'\n", .{r}) catch {};
        remoteHint(ctx.err);
        return common.exit_error;
    }

    const repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    const s = issuez.Sync(B).fromRepo(repo);
    // A clone that can't push sends through the forge instead.
    const sending = issuez.mirror.sender.configured(B, repo.backend, ctx.arena, r) == true;
    // One that can sends its own new issues and comments as you first.
    const as_me = cmd_send.asMe(B, ctx, repo.backend, r);

    // What was sent comes back in the remote's copy: that one is taken.
    const delivery = if (cmd_send.checker(B, ctx, repo.backend, r, as_me != null)) |c|
        c.delivery()
    else
        null;
    if (mode == .merge) {
        const report = s.merge(arena, r, .{
            .fetch = fetch,
            .check = check,
            .follow = !sending,
            .delivery = delivery,
        }) catch |e| return syncError(B, ctx, e, r);
        output.printMerge(ctx.out, ctx.err, r, report, check);
        return common.exit_ok;
    }
    if (send and sending) return cmd_send.run(B, ctx, repo, r, null);
    if (send) if (as_me) |x| cmd_send.asAuthor(B, ctx, repo, r, x, null);
    const report = s.push(arena, r, .{ .delivery = delivery }) catch |e| {
        const code = syncError(B, ctx, e, r);
        // Refused: maybe you can't push there; then the forge it is.
        if (send and e == error.PushFailed and cmd_send.offer(B, ctx, repo.backend, r))
            return cmd_send.run(B, ctx, repo, r, null);
        return code;
    };
    output.printPush(ctx.out, ctx.err, r, report);
    if (as_me != null) cmd_send.forget(B, ctx, repo, r);
    return common.exit_ok;
}

const SyncFlags = struct {
    remote: ?[]const u8 = null,
    no_mirror: bool = false,
    no_send: bool = false,
    no_remote: bool = false,
    mirror_names: std.ArrayList([]const u8) = .empty,
    issue_texts: std.ArrayList([]const u8) = .empty,
    event: ?[]const u8 = null,
    full: bool = false,
    incremental: bool = false,
    dry_run: bool = false,
    confirm: bool = false,
    quiet: bool = false,
    json: bool = false,
    max_text: ?[]const u8 = null,
    transport: ?[]const u8 = null,
};

/// What a sync did, for `--json`.
const SyncReport = struct {
    remote: ?[]const u8 = null,
    merged: ?issuez.sync.MergeReport = null,
    pushed: ?issuez.sync.PushReport = null,
    result: ?issuez.mirror.run.Result = null,
    sent: ?issuez.mirror.sender.Result = null,
    send_offer: ?cmd_send.Offer = null,
    sign_in: ?issuez.auth.login.Wanted = null,
    /// Where it stopped: setup, merge, send, mirror, push, publish-state.
    phase: ?[]const u8 = "setup",
};

/// `git issue sync`: merge from the remote, send what goes to the forge as
/// you, run the mirrors, push. Each part can be left out: `--no-remote`,
/// `--no-send`, `--no-mirror`. With `--json`, one object, failed or not.
fn sync(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    var f: SyncFlags = .{};
    if (common.parseArgs(ctx, argv, .{
        .command = "sync",
        .help = sync_help,
        .positionals = .{ .only = .{ &f.remote, "unexpected argument" } },
        .flags = &.{
            .{ "--mirror", .{ .list = &f.mirror_names } },
            .{ "--no-mirror", .{ .on = &f.no_mirror } },
            .{ "--no-send", .{ .on = &f.no_send } },
            .{ "--no-remote", .{ .on = &f.no_remote } },
            .{ "--issue", .{ .list = &f.issue_texts } },
            .{ "--event", .{ .text = &f.event } },
            .{ "--full", .{ .on = &f.full } },
            .{ "--incremental", .{ .on = &f.incremental } },
            .{ "--dry-run", .{ .on = &f.dry_run } },
            .{ "--confirm", .{ .on = &f.confirm } },
            .{ "--quiet", .{ .on = &f.quiet } },
            .{ "--json", .{ .on = &f.json } },
            .{ "--max-writes", .{ .text = &f.max_text } },
            .{ "--transport", .{ .text = &f.transport } },
        },
    })) |exit| return exit;
    var rep: SyncReport = .{};
    const code = syncWith(B, ctx, f, &rep);
    if (f.json) {
        rep.sign_in = ctx.sign_in;
        var js = json.begin(ctx.out);
        const problem = json.problemOf(ctx.err, ctx.err_kept);
        syncJson(&js, rep, code, problem) catch |e| return json.failed(ctx.err, e);
        json.end(&js) catch |e| return json.failed(ctx.err, e);
    }
    return code;
}

fn syncWith(
    comptime B: type,
    ctx: *context.Context(B),
    f: SyncFlags,
    rep: *SyncReport,
) u8 {
    const arena = ctx.arena;
    // `--incremental` isn't: a hook's sync takes it whether this clone runs
    // the mirrors or not.
    const forge_only = f.issue_texts.items.len > 0 or f.event != null or f.full or
        f.confirm or f.max_text != null or f.transport != null;
    if (f.no_mirror and (f.mirror_names.items.len > 0 or forge_only))
        return common.fail(ctx.err, "error: --no-mirror runs no mirror: --mirror, --issue, " ++
            "--event, --full, --confirm, --max-writes and --transport " ++
            "are for the mirrors\n");
    if (f.full and f.incremental)
        return common.fail(ctx.err, "error: --full lists every issue, --incremental what " ++
            "changed: one of them\n");
    if (f.event != null and f.issue_texts.items.len == 0)
        return common.fail(ctx.err, "error: --event says what an event showed of an " ++
            "--issue: name the issue too\n");
    if (f.no_mirror and f.no_remote)
        return common.fail(ctx.err, "error: --no-mirror and --no-remote leave nothing to sync\n");
    if (f.no_remote and f.remote != null)
        return common.fail(ctx.err, "error: --no-remote syncs no remote: leave out <remote>\n");
    var max_writes: ?u32 = null;
    if (f.max_text) |t| max_writes = std.fmt.parseInt(u32, t, 10) catch
        return common.fail(ctx.err, "error: --max-writes takes a number\n");

    var repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    // The remote: the one named, or the default.
    const r: ?[]const u8 = if (f.no_remote) null else f.remote orelse
        (issuez.sync.defaultRemote(B, arena, repo.backend) catch |e| switch (e) {
            error.UnknownIssueRemote => return common.fail(
                ctx.err,
                "error: git config issue.remote names no remote here\n",
            ),
            else => |x| {
                common.reportRepoError(B, ctx, x);
                return common.exit_error;
            },
        }) orelse {
        ctx.err.writeAll(
            "error: no remote to sync with; a remote or provider is required\n",
        ) catch {};
        remoteHint(ctx.err);
        ctx.err.writeAll("       or sync the forges only: git issue sync --no-remote\n") catch {};
        return common.exit_error;
    };
    if (r) |name| if (!issuez.backend.contract.isValidRemoteTarget(name)) {
        ctx.err.print("error: invalid remote name '{s}'\n", .{name}) catch {};
        remoteHint(ctx.err);
        return common.exit_error;
    };
    rep.remote = r;

    // The mirrors: those named, or every one trusted here.
    const on = !f.no_mirror and (f.no_remote or f.mirror_names.items.len > 0 or
        (issuez.repo_config.mirrorOnSync(B, arena, repo.backend, cmd_send.inCi(B, ctx)) catch
            false));
    const picked: cmd_mirror.Selection = if (on)
        cmd_mirror.select(B, ctx, repo, f.mirror_names.items) orelse return cmd_mirror.exit_setup
    else
        .{};
    const mirrors = picked.run;
    // Untrusted, and named or the only ones that could run: refused.
    const needed = f.mirror_names.items.len > 0 or
        (mirrors.len == 0 and (forge_only or f.no_remote));
    if (picked.untrusted.len > 0 and needed) {
        cmd_mirror.untrustedLine(ctx, picked.untrusted, false);
        rep.result = untrustedResult(arena, picked.untrusted);
        return cmd_mirror.exit_setup;
    }
    if (mirrors.len == 0 and (forge_only or f.no_remote)) {
        ctx.err.writeAll("error: no mirror to run: .gitissuez names none; " ++
            "git issue mirror add <address> adds one\n") catch {};
        return cmd_mirror.exit_setup;
    }
    if (picked.untrusted.len > 0) cmd_mirror.untrustedLine(ctx, picked.untrusted, true);
    // `--issue` and `--event`, as this clone has the issues; with a remote,
    // after the merge, which may bring the one named.
    var only: []const issuez.mirror.run.Only = &.{};
    if (r == null) only = onlyOf(B, ctx, repo, mirrors, f) orelse return cmd_mirror.exit_setup;

    // Text goes to stdout unless --json has it; --quiet keeps what didn't
    // change to itself.
    var discard_buf: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    const text_out: *std.Io.Writer = if (f.json) &discarding.writer else ctx.out;
    var code: u8 = common.exit_error;
    rep.phase = "merge";
    // Read before a dry run's preview, whose git has a config of its own.
    // A clone that can't push sends through the forge instead.
    const sending = r != null and
        issuez.mirror.sender.configured(B, repo.backend, ctx.arena, r.?) == true;
    const to = if (sending) cmd_send.target(B, ctx, repo.backend, r.?) else null;
    // One that can sends its own new issues and comments as you first.
    const as_me = if (r) |name| cmd_send.asMe(B, ctx, repo.backend, name) else null;
    var preview: if (B == issuez.GitProcess) ?B.Import else ?void = null;
    defer if (B == issuez.GitProcess) if (preview) |*p| {
        p.deinit();
    };
    if (B == issuez.GitProcess and f.dry_run and r != null) {
        preview = repo.backend.beginSyncPreview(arena, r.?) catch |e| {
            code = syncError(B, ctx, e, r.?);
            return code;
        };
        repo.backend = &preview.?.git;
    }
    const s = issuez.Sync(B).fromRepo(repo);
    const target = if (B == issuez.GitProcess and preview != null and
        !issuez.backend.contract.isValidRemoteName(r.?))
        issuez.sync.remoteKey(arena, r.?) catch return common.oom(ctx.err)
    else
        r;
    var delivery: ?issuez.sync.DeliveryCheck = null;
    var remote_mirror: ?cmd_mirror.RemoteMirror = null;
    defer if (remote_mirror) |*rm| rm.deinit();
    if (r) |name| {
        if (!f.dry_run) {
            if (cmd_send.checker(B, ctx, repo.backend, name, as_me != null)) |c|
                delivery = c.delivery();
        }
        // A mirror of the remote's own repository says whether its refs
        // moved: unmoved, no fetch (a connection that is most of a sync
        // with nothing to do). With no mirror to run, any trusted one.
        const asked = if (mirrors.len > 0) mirrors else cmd_mirror.trustedMirrors(B, ctx, repo);
        if (!f.dry_run and asked.len > 0)
            remote_mirror =
                cmd_mirror.openRemoteMirror(B, ctx, repo.backend, asked, name, f.transport);
        const unmoved = if (remote_mirror) |*rm| cmd_mirror.remoteUnchanged(
            B,
            ctx,
            repo,
            rm,
            target.?,
            if (mirrors.len > 0) .{ .full = f.full, .incremental = f.incremental } else null,
            f.issue_texts.items.len == 0 and f.event == null,
            if (repo.identity(arena, null)) |id| id.committer.time else |_| 0,
        ) else false;
        // The mirror states with the issues: one connection, not two.
        const states: []const []const u8 = if (mirrors.len == 0) &.{} else arena.dupe(
            []const u8,
            &.{issuez.mirror.state.fetchSpec(arena, target.?) catch return common.oom(ctx.err)},
        ) catch return common.oom(ctx.err);
        const report = s.merge(arena, target.?, .{
            .seen_current = unmoved,
            .check = f.dry_run and B != issuez.GitProcess,
            .follow = !sending,
            .delivery = delivery,
            .progress = ctx.sync_progress,
            .also_fetch = states,
        }) catch |e| {
            code = syncError(B, ctx, e, name);
            return code;
        };
        rep.merged = report;
        if (!f.quiet or mergeMoved(report))
            output.printMerge(text_out, ctx.err, name, report, f.dry_run);
        only = onlyOf(B, ctx, repo, mirrors, f) orelse return cmd_mirror.exit_setup;
        rep.phase = "send";
        // A clone that can't push sends through the forge instead.
        const out = ctx.out;
        ctx.out = text_out;
        defer ctx.out = out;
        if (f.no_send) {} else if (f.dry_run) {
            if (to) |x| cmd_send.preview(B, ctx, repo, name, x, .outsider);
            if (as_me) |x| cmd_send.preview(B, ctx, repo, name, x.repository, .author);
        } else if (sending) {
            issuez.sync.Progress.report(ctx.sync_progress, .sending);
            code = cmd_send.run(B, ctx, repo, name, &rep.sent);
            if (code == common.exit_ok) rep.phase = null;
            return code;
        } else if (as_me) |x| {
            issuez.sync.Progress.report(ctx.sync_progress, .sending);
            cmd_send.asAuthor(B, ctx, repo, name, x, &rep.sent);
        }
    }

    // The mirrors between: what the forges changed goes out with the push.
    rep.phase = "mirror";
    if (mirrors.len != 0) issuez.sync.Progress.report(ctx.sync_progress, .mirroring);
    const mirrored: u8 = if (mirrors.len == 0) common.exit_ok else cmd_mirror.run(
        B,
        ctx,
        repo,
        ctx.repoConfig(),
        mirrors,
        .{
            .only = only,
            .full = f.full,
            .incremental = f.incremental,
            .dry_run = f.dry_run,
            .confirm = f.confirm,
            .quiet = f.quiet or !f.dry_run,
            .max_writes = max_writes orelse
                if (ctx.repo_config) |c| c.settings.max_writes else 500,
            .transport = f.transport,
            .remote = r != null,
            .caller_syncs = target,
            .states_fetched = r != null and mirrors.len > 0,
            .opened = if (remote_mirror) |*rm| rm else null,
            .print = !f.json,
            .result = &rep.result,
        },
    );
    if (signedOut(rep.result)) |name| if (ctx.repo_config) |c| if (c.mirror(name)) |m| {
        if (m.repository()) |x| cmd_send.wanted(B, ctx, x, .mirror) else |_| {}
    };

    if (r) |name| if (!f.dry_run) {
        rep.phase = "push";
        // The merge just brought `seen/` up to date.
        const report = s.push(arena, name, .{
            .fetch = false,
            .delivery = delivery,
            .progress = ctx.sync_progress,
        }) catch |e| {
            code = syncError(B, ctx, e, name);
            if (!f.no_send and ctx.sync_offer and e == error.PushFailed) {
                rep.send_offer = cmd_send.probe(B, ctx, repo.backend, name);
            }
            // Machine callers get the failure without an interactive prompt.
            if (!f.no_send and !f.json and e == error.PushFailed and
                cmd_send.offer(B, ctx, repo.backend, name))
            {
                rep.phase = "send";
                issuez.sync.Progress.report(ctx.sync_progress, .sending);
                code = cmd_send.run(B, ctx, repo, name, &rep.sent);
                if (code == common.exit_ok) rep.phase = null;
            }
            return code;
        };
        rep.pushed = report;
        if (!f.quiet or pushMoved(report)) output.printPush(text_out, ctx.err, name, report);
        if (as_me != null) cmd_send.forget(B, ctx, repo, name);
        if (mirrors.len > 0 and rep.result != null and report.skipped_quarantined == 0) {
            rep.phase = "publish-state";
            const published = cmd_mirror.publishStates(B, ctx, repo, name, mirrors);
            // States moved there (75) don't hide a mirror's failure (1), nor
            // what waits for you (2).
            const worse = published == common.exit_tempfail and
                (mirrored == common.exit_error or mirrored == cmd_mirror.exit_setup);
            if (published != common.exit_ok and !worse) {
                code = published;
                return code;
            }
        }
    };

    code = mirrored;
    rep.phase = if (code == common.exit_ok) null else "mirror";
    return code;
}

/// `--issue`, with what `--event` showed of its issue; null after
/// printing why.
fn onlyOf(
    comptime B: type,
    ctx: *context.Context(B),
    repo: issuez.engine.Repo(B),
    mirrors: []const issuez.repo_config.Mirror,
    f: SyncFlags,
) ?[]const issuez.mirror.run.Only {
    const only = cmd_mirror.onlyAll(B, ctx, repo, mirrors, f.issue_texts.items) orelse
        return null;
    if (f.event) |path| if (!cmd_mirror.withEvent(B, ctx, mirrors, only, path)) return null;
    return only;
}

/// Mirrors that were to run but aren't trusted here, as failures.
fn untrustedResult(
    arena: std.mem.Allocator,
    mirrors: []const issuez.repo_config.Mirror,
) ?issuez.mirror.run.Result {
    const failures = arena.alloc(issuez.mirror.run.Failure, mirrors.len) catch return null;
    for (failures, mirrors) |*x, m| x.* = .{
        .target = m.name,
        .number = null,
        .err = error.NotTrusted,
        .problem = "",
    };
    return .{ .pulled = &.{}, .pushed = &.{}, .failures = failures };
}

/// The first mirror whose forge refused the login.
fn signedOut(result: ?issuez.mirror.run.Result) ?[]const u8 {
    const res = result orelse return null;
    for (res.failures) |f| if (f.err == error.NotSignedIn) return f.target;
    for (res.pushed) |p| {
        if (p.stopped) |e| if (e == error.NotSignedIn) return p.target;
        for (p.failures) |f| if (f.err == error.NotSignedIn) return p.target;
    }
    return null;
}

fn mergeMoved(report: issuez.sync.MergeReport) bool {
    for (report.entries) |e| switch (e.outcome) {
        .up_to_date, .local_ahead => if (e.conflicts.len > 0) return true,
        else => return true,
    };
    return report.revisions > 0 or report.patches.len > 0;
}

fn pushMoved(report: issuez.sync.PushReport) bool {
    return report.pushed > 0 or report.attachment_refs > 0 or report.merges.len > 0 or
        report.revisions > 0 or report.skipped_quarantined > 0 or report.lfs_uploaded > 0;
}

/// The mirrors' result (`cmd_mirror.resultFields`), and the
/// remote's: `remote: {name, merged: {<outcome>: n}, pushed}`, null with
/// `--no-remote`. `problem`, when the run has none: why it failed.
fn syncJson(
    s: *json.Stringify,
    rep: SyncReport,
    code: u8,
    problem: ?[]const u8,
) json.Error!void {
    try s.beginObject();
    try s.objectField("exit_code");
    try s.write(code);
    try s.objectField("failed_phase");
    try s.write(if (code == common.exit_ok) null else rep.phase);
    try cmd_mirror.resultFields(s, rep.result, if (code == common.exit_ok) null else problem);
    try s.objectField("send_offer");
    try s.write(rep.send_offer);
    try s.objectField("sign_in");
    if (rep.sign_in) |w| {
        try s.beginObject();
        try s.objectField("forge");
        try s.write(@tagName(w.repository.forge));
        try s.objectField("host");
        try s.write(w.repository.host);
        try s.objectField("for");
        try s.write(@tagName(w.purpose));
        try s.endObject();
    } else try s.write(null);
    try s.objectField("delivery");
    if (rep.sent) |d| {
        try s.beginObject();
        try s.objectField("repository");
        try s.write(d.repository);
        try s.objectField("login");
        try s.write(d.account.login);
        try s.objectField("writes");
        try s.write(d.writes);
        try s.objectField("sent");
        try s.beginObject();
        inline for (std.meta.tags(issuez.mirror.sender.What)) |what| {
            try s.objectField(@tagName(what));
            try s.write(d.count(what));
        }
        try s.endObject();
        try s.objectField("held");
        try s.write(d.held);
        try s.objectField("failures");
        try s.beginArray();
        for (d.failures) |f| {
            try cmd_mirror.failureJson(s, "id", f.id, f.number, f.err, f.problem);
        }
        try s.endArray();
        try s.objectField("stopped");
        try s.write(if (d.stopped) |e| @errorName(e) else null);
        try s.objectField("problem");
        try s.write(if (d.problem.len == 0) null else d.problem);
        try s.endObject();
    } else try s.write(null);
    try s.objectField("remote");
    if (rep.remote) |name| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(name);
        try s.objectField("merged");
        try s.beginObject();
        if (rep.merged) |m| {
            const Tag = std.meta.Tag(issuez.sync.Outcome);
            inline for (comptime std.meta.tags(Tag)) |t| {
                try s.objectField(@tagName(t));
                try s.write(m.count(t));
            }
        }
        try s.endObject();
        try s.objectField("pushed");
        try s.write(if (rep.pushed) |p| p.pushed else 0);
        try s.objectField("patches");
        try s.beginArray();
        if (rep.merged) |m| for (m.patches) |p| try output.followedJson(s, p);
        if (rep.pushed) |x| for (x.merges) |m| for (m.patches) |p|
            try output.followedJson(s, p);
        try s.endArray();
        try s.endObject();
    } else try s.write(null);
    try s.endObject();
}

fn remoteHint(err: *std.Io.Writer) void {
    err.writeAll(
        "       issues sync through a named remote; add one with:\n" ++
            "       git remote add <name> <url-or-path>\n",
    ) catch {};
}

fn syncError(comptime B: type, ctx: *context.Context(B), e: anyerror, remote: []const u8) u8 {
    switch (e) {
        error.UnknownRemote => {
            ctx.err.print("error: remote '{s}' does not exist\n", .{remote}) catch {};
            remoteHint(ctx.err);
            return common.exit_error;
        },
        error.FetchFailed => ctx.err.print(
            "error: failed to fetch issues from '{s}'\n",
            .{remote},
        ) catch {},
        error.PushFailed => ctx.err.print(
            "error: failed to push issues to '{s}'\n",
            .{remote},
        ) catch {},
        error.PushRoundsExhausted => ctx.err.print(
            "error: '{s}' kept changing while pushing; try again\n",
            .{remote},
        ) catch {},
        error.LfsUnavailable => {
            ctx.err.print(
                "error: this clone has attachment bytes '{s}' doesn't have yet, and\n" ++
                    "       git-lfs isn't installed to upload them; nothing was pushed.\n" ++
                    "       Install git-lfs (https://git-lfs.com) and push again.\n",
                .{remote},
            ) catch {};
            return common.exit_error;
        },
        error.LfsUploadFailed => ctx.err.print(
            "error: git-lfs couldn't upload the attachment objects to '{s}', so\n" ++
                "       nothing was pushed (does it have an LFS server? see 'git lfs env')\n",
            .{remote},
        ) catch {},
        else => return common.repoFailed(B, ctx, e),
    }
    common.printGitDetail(B, ctx, e);
    return common.exit_error;
}
