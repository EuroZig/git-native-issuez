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
    \\usage: git issue push <remote>
    \\
    \\Push local issue changes to a remote. If the remote has newer changes,
    \\they are merged first and the push is retried.
    \\
    \\Options:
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
    \\<provider>:<owner>/<repo> (github, gitea, forgejo), as upstream's.
    \\
    \\Without push access, your own issues, comments and reactions can go
    \\to the forge as you instead (its primary mirror, else the remote's
    \\forge, with your token): asked once when a push is refused, or set
    \\with git config issue.<remote>.send true. Once the repository's
    \\mirror has brought them in, the next sync takes its copy.
    \\
    \\With push access, your new issues and comments, and edits of what
    \\you posted, go to the primary mirror's forge as you before the push
    \\when you saved a token for it (not in CI); the repository's mirror
    \\links them instead of posting copies. git config issue.sendAsMe false
    \\turns it off, true sends with any token, to the remote's forge too.
    \\
    \\Options:
    \\   --mirror <name>     Only this mirror (repeatable); it must be trusted
    \\   --no-mirror         Don't run the mirrors (always: git config issue.mirrorOnSync
    \\                       false; --mirror still runs one)
    \\   --no-remote         The forges only: no merge from or push to a git remote
    \\   --issue <issue>     Only this issue on the forges (repeatable): its URL on a
    \\                       mirror's forge, <mirror>#<n>, or one here (an ID prefix,
    \\                       #n). Read by its number instead of listing each forge,
    \\                       for an event or webhook; a full sync catches the rest
    \\   --full              List every issue on every forge, not only what changed
    \\                       since the last run (done at least once a day: deletes,
    \\                       transfers and reactions there show only then)
    \\   --dry-run           Preview the merge and forge changes without changing
    \\                       this clone's refs or sending anything
    \\   --confirm           Let through deletes held by mirrors.maxDeletes
    \\   --max-writes <n>    At most n writes per forge (default mirrors.maxWrites, 500)
    \\   --transport <t>     auto, http or cli (default: issue.transport, else auto)
    \\   --quiet             Print nothing unless something changed or failed
    \\   --json              The forges' result as JSON, with the remote's (remote)
    \\   -h, --help          Show this help
    \\
    \\Exit status: 0 done; 1 something failed (what landed stays); 2 the
    \\setup (no or untrusted mirrors, visibility) or held deletes; 75 try
    \\again later (a rate limit, the write budget, another run). Made for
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
    const merge_flags = [_]common.Flag{
        .{ "--check", .{ .on = &check } },
        .{ "--no-fetch", .{ .off = &fetch } },
    };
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
            .sync, .push => &.{},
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
    const s = issuez.Sync(B).init(repo.backend);
    // A clone that can't push sends through the forge instead.
    const sending = cmd_send.setting(B, ctx, repo.backend, r) == .yes;
    // One that can sends its own new issues and comments as you first.
    const as_me = if (mode != .merge) cmd_send.asMe(B, ctx, repo.backend, r) else null;

    // What was sent comes back in the remote's copy: that one is taken.
    const author = !sending and cmd_send.asMe(B, ctx, repo.backend, r) != null;
    const delivery = if (cmd_send.checker(B, ctx, repo.backend, r, author)) |c|
        c.delivery()
    else
        null;
    if (mode == .merge) {
        const report = s.merge(arena, r, .{
            .fetch = fetch,
            .check = check,
            .delivery = delivery,
        }) catch |e| return syncError(B, ctx, e, r);
        output.printMerge(ctx.out, ctx.err, r, report, check);
    }
    if (sending and mode != .merge) return cmd_send.run(B, ctx, repo, r, null);
    if (as_me) |x| cmd_send.asAuthor(B, ctx, repo, r, x, null);
    if (mode == .push) {
        const pushed = s.push(arena, r, .{ .delivery = delivery });
        const report = pushed catch |e| {
            const code = syncError(B, ctx, e, r);
            // Refused: maybe you can't push there; then the forge it is.
            if (e == error.PushFailed and cmd_send.offer(B, ctx, repo.backend, r))
                return cmd_send.run(B, ctx, repo, r, null);
            return code;
        };
        output.printPush(ctx.out, ctx.err, r, report);
        if (as_me != null) cmd_send.forget(B, ctx, repo, r);
    }
    return common.exit_ok;
}

/// `git issue sync`: merge from the remote, send what goes to the forge as
/// you, run the mirrors, push. Each part can be left out: `--no-remote`,
/// `--no-mirror`.
fn sync(comptime B: type, ctx: *context.Context(B), argv: []const []const u8) u8 {
    const arena = ctx.arena;
    var remote_arg: ?[]const u8 = null;
    var no_mirror = false;
    var no_remote = false;
    var mirror_names: std.ArrayList([]const u8) = .empty;
    var issue_texts: std.ArrayList([]const u8) = .empty;
    var full = false;
    var dry_run = false;
    var confirm = false;
    var quiet = false;
    var as_json = false;
    var max_text: ?[]const u8 = null;
    var transport: ?[]const u8 = null;
    if (common.parseArgs(ctx, argv, .{
        .command = "sync",
        .help = sync_help,
        .positionals = .{ .only = .{ &remote_arg, "unexpected argument" } },
        .flags = &.{
            .{ "--mirror", .{ .list = &mirror_names } },
            .{ "--no-mirror", .{ .on = &no_mirror } },
            .{ "--no-remote", .{ .on = &no_remote } },
            .{ "--issue", .{ .list = &issue_texts } },
            .{ "--full", .{ .on = &full } },
            .{ "--dry-run", .{ .on = &dry_run } },
            .{ "--confirm", .{ .on = &confirm } },
            .{ "--quiet", .{ .on = &quiet } },
            .{ "--json", .{ .on = &as_json } },
            .{ "--max-writes", .{ .text = &max_text } },
            .{ "--transport", .{ .text = &transport } },
        },
    })) |exit| return exit;
    const forge_only = issue_texts.items.len > 0 or full or confirm or max_text != null or
        transport != null;
    if (no_mirror and (mirror_names.items.len > 0 or forge_only))
        return common.fail(ctx.err, "error: --no-mirror runs no mirror: --mirror, --issue, " ++
            "--full, --confirm, --max-writes and --transport are for the mirrors\n");
    if (no_mirror and no_remote)
        return common.fail(ctx.err, "error: --no-mirror and --no-remote leave nothing to sync\n");
    if (no_remote and remote_arg != null)
        return common.fail(ctx.err, "error: --no-remote syncs no remote: leave out <remote>\n");
    var max_writes: ?u32 = null;
    if (max_text) |t| max_writes = std.fmt.parseInt(u32, t, 10) catch
        return common.fail(ctx.err, "error: --max-writes takes a number\n");

    var repo = common.openRepo(B, ctx) orelse return common.exit_fatal;
    // The remote: the one named, or the default.
    const r: ?[]const u8 = if (no_remote) null else remote_arg orelse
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

    // The mirrors: those named, or every one trusted here.
    const on = !no_mirror and (no_remote or mirror_names.items.len > 0 or
        (issuez.repo_config.mirrorOnSync(B, arena, repo.backend) catch true));
    const mirrors: []const issuez.repo_config.Mirror = if (on)
        cmd_mirror.select(B, ctx, repo, mirror_names.items) orelse return cmd_mirror.exit_setup
    else
        &.{};
    if (mirrors.len == 0 and (forge_only or no_remote)) {
        ctx.err.writeAll("error: no mirror to run: name them in .gitissuez and trust them " ++
            "(git issue mirror trust)\n") catch {};
        return cmd_mirror.exit_setup;
    }
    const only = cmd_mirror.onlyAll(B, ctx, repo, mirrors, issue_texts.items) orelse
        return cmd_mirror.exit_setup;

    // Text goes to stdout unless --json has it; --quiet keeps what didn't
    // change to itself.
    var discard_buf: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buf);
    const text_out: *std.Io.Writer = if (as_json) &discarding.writer else ctx.out;
    var merged: ?issuez.sync.MergeReport = null;
    var pushed_report: ?issuez.sync.PushReport = null;
    var result: ?issuez.mirror.run.Result = null;
    var sent: ?issuez.mirror.sender.Result = null;
    var send_offer: ?cmd_send.Offer = null;
    var code: u8 = common.exit_error;
    var phase: ?[]const u8 = "merge";
    defer if (as_json) {
        var js = json.begin(ctx.out);
        const written = syncJson(
            &js,
            r,
            merged,
            pushed_report,
            result,
            sent,
            send_offer,
            code,
            phase,
        );
        if (written) |_| {
            json.end(&js) catch |e| {
                _ = json.failed(ctx.err, e);
            };
        } else |e| {
            _ = json.failed(ctx.err, e);
        }
    };
    var preview: if (B == issuez.GitProcess) ?B.Import else ?void = null;
    defer if (B == issuez.GitProcess) if (preview) |*p| {
        p.deinit();
    };
    if (B == issuez.GitProcess and dry_run and r != null) {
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
    var as_me: ?issuez.mirror.sender.AsMe = null;
    if (r) |name| {
        const send_enabled = !no_mirror and !dry_run;
        const sending = send_enabled and cmd_send.setting(B, ctx, repo.backend, name) == .yes;
        as_me = if (!send_enabled or sending) null else cmd_send.asMe(B, ctx, repo.backend, name);
        if (send_enabled) {
            if (cmd_send.checker(B, ctx, repo.backend, name, as_me != null)) |c|
                delivery = c.delivery();
        }
        const report = s.merge(arena, target.?, .{
            .check = dry_run and B != issuez.GitProcess,
            .delivery = delivery,
            .progress = ctx.sync_progress,
        }) catch |e| {
            code = syncError(B, ctx, e, name);
            return code;
        };
        merged = report;
        if (!quiet or mergeMoved(report))
            output.printMerge(text_out, ctx.err, name, report, dry_run);
        phase = "send";
        // A clone that can't push sends through the forge instead.
        const out = ctx.out;
        ctx.out = text_out;
        defer ctx.out = out;
        if (sending) {
            issuez.sync.Progress.report(ctx.sync_progress, .sending);
            code = cmd_send.run(B, ctx, repo, name, &sent);
            if (code == common.exit_ok) phase = null;
            return code;
        }
        if (as_me) |x| {
            issuez.sync.Progress.report(ctx.sync_progress, .sending);
            cmd_send.asAuthor(B, ctx, repo, name, x, &sent);
        }
    }

    // The mirrors between: what the forges changed goes out with the push.
    phase = "mirror";
    if (mirrors.len != 0) issuez.sync.Progress.report(ctx.sync_progress, .mirroring);
    const mirrored: u8 = if (mirrors.len == 0) common.exit_ok else cmd_mirror.run(
        B,
        ctx,
        repo,
        if (ctx.repo_config) |*c| c else null,
        mirrors,
        .{
            .only = only,
            .full = full,
            .dry_run = dry_run,
            .confirm = confirm,
            .quiet = quiet or !dry_run,
            .max_writes = max_writes orelse
                if (ctx.repo_config) |c| c.settings.max_writes else 500,
            .transport = transport,
            .remote = r != null,
            .caller_syncs = target,
            .print = !as_json,
            .result = &result,
        },
    );

    if (r) |name| if (!dry_run) {
        phase = "push";
        // The merge just brought `seen/` up to date.
        const report = s.push(arena, name, .{
            .fetch = false,
            .delivery = delivery,
            .progress = ctx.sync_progress,
        }) catch |e| {
            code = syncError(B, ctx, e, name);
            if (!no_mirror and ctx.sync_offer and e == error.PushFailed) {
                send_offer = cmd_send.probe(B, ctx, repo.backend, name);
            }
            // Machine callers get the failure without an interactive prompt.
            if (!no_mirror and !as_json and e == error.PushFailed and
                cmd_send.offer(B, ctx, repo.backend, name))
            {
                phase = "send";
                issuez.sync.Progress.report(ctx.sync_progress, .sending);
                code = cmd_send.run(B, ctx, repo, name, &sent);
                if (code == common.exit_ok) phase = null;
            }
            return code;
        };
        pushed_report = report;
        if (!quiet or pushMoved(report)) output.printPush(text_out, ctx.err, name, report);
        if (as_me != null) cmd_send.forget(B, ctx, repo, name);
        if (mirrors.len > 0 and result != null and report.skipped_quarantined == 0) {
            phase = "publish-state";
            code = cmd_mirror.publishStates(B, ctx, repo, name, mirrors);
            if (code != common.exit_ok) return code;
        }
    };

    code = mirrored;
    phase = if (code == common.exit_ok) null else "mirror";
    return code;
}

fn mergeMoved(report: issuez.sync.MergeReport) bool {
    for (report.entries) |e| switch (e.outcome) {
        .up_to_date, .local_ahead => if (e.conflicts.len > 0) return true,
        else => return true,
    };
    return false;
}

fn pushMoved(report: issuez.sync.PushReport) bool {
    return report.pushed > 0 or report.attachment_refs > 0 or report.merges.len > 0 or
        report.skipped_quarantined > 0 or report.lfs_uploaded > 0;
}

/// The mirrors' result (`cmd_mirror.resultFields`), and the
/// remote's: `remote: {name, merged: {<outcome>: n}, pushed}`, null with
/// `--no-remote`.
fn syncJson(
    s: *json.Stringify,
    remote: ?[]const u8,
    merged: ?issuez.sync.MergeReport,
    pushed: ?issuez.sync.PushReport,
    result: ?issuez.mirror.run.Result,
    sent: ?issuez.mirror.sender.Result,
    send_offer: ?cmd_send.Offer,
    code: u8,
    failed_phase: ?[]const u8,
) json.Error!void {
    try s.beginObject();
    try s.objectField("exit_code");
    try s.write(code);
    try s.objectField("failed_phase");
    try s.write(failed_phase);
    try cmd_mirror.resultFields(s, result);
    try s.objectField("send_offer");
    try s.write(send_offer);
    try s.objectField("delivery");
    if (sent) |d| {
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
    if (remote) |name| {
        try s.beginObject();
        try s.objectField("name");
        try s.write(name);
        try s.objectField("merged");
        try s.beginObject();
        if (merged) |m| {
            const Tag = std.meta.Tag(issuez.sync.Outcome);
            inline for (comptime std.meta.tags(Tag)) |t| {
                try s.objectField(@tagName(t));
                try s.write(m.count(t));
            }
        }
        try s.endObject();
        try s.objectField("pushed");
        try s.write(if (pushed) |p| p.pushed else 0);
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
